# Copyright (c) 2026 bunbun-digital and contributors. SPDX-License-Identifier: Apache-2.0
# Mock the storage cmdlets. This test must never access or change a physical disk.
# Runs from a source checkout or from a release package, where usb_writer.ps1 sits beside this test.
param([string]$WriterPath)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (!$WriterPath) {
    $WriterPath = Join-Path $PSScriptRoot '..\crates\builder-core\src\usb_writer.ps1'
    if (!(Test-Path -LiteralPath $WriterPath)) { $WriterPath = Join-Path $PSScriptRoot 'usb_writer.ps1' }
}
if (!(Test-Path -LiteralPath $WriterPath -PathType Leaf)) { throw "USB writer script not found: $WriterPath" }
$helper = (Resolve-Path -LiteralPath $WriterPath).Path
$buildDir = Join-Path $PSScriptRoot '..\build'
$scratch = if (Test-Path -LiteralPath $buildDir -PathType Container) { $buildDir } else { [IO.Path]::GetTempPath() }
$root = Join-Path $scratch ('usb-preflight-' + [guid]::NewGuid().ToString('N'))
$preflightFixtureRoot = $root
$null = New-Item -ItemType Directory -Path $root -Force
$efi = Join-Path $root 'efi'
$null = New-Item -ItemType Directory -Path $efi
$iso = Join-Path $root 'base.iso'
[IO.File]::WriteAllBytes($iso, [byte[]](1,2,3))
$hash = (Get-FileHash -LiteralPath $iso -Algorithm SHA256).Hash.ToLowerInvariant()
$efiHashes = @{}
foreach ($name in @('shimx64.efi','grubx64.efi','mmx64.efi')) {
    $path = Join-Path $efi $name
    [IO.File]::WriteAllBytes($path, [Text.Encoding]::ASCII.GetBytes($name))
    $efiHashes[$name] = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
}
$report = Join-Path $root 'report'
$null = New-Item -ItemType Directory -Path $report
$request = [ordered]@{
    iso = $iso; efi_dir = $efi; iso_sha256 = $hash; efi_sha256 = $efiHashes
    disk_number = 4; disk_unique_id = 'USB-ID'; disk_bytes = [UInt64]64000000000
    report_dir = $report
    disk_path = 'USB-PATH'; serial_number = 'USB-SERIAL'; layout_stamp = 'RAW|'; initialize = $true; erase_crispawn_data = $false
}
$requestPath = Join-Path $root 'request.json'
$request | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $requestPath -Encoding UTF8
$script:mockDisk = [pscustomobject]@{
    Number = 4; UniqueId = 'USB-ID'; Path = 'USB-PATH'; SerialNumber = 'USB-SERIAL'
    Size = [UInt64]64000000000; BusType = 'USB'; PartitionStyle = 'RAW'
    IsBoot = $false; IsSystem = $false; IsOffline = $false; IsReadOnly = $false
}
$script:mockParts = @()
$script:mockDirty = $false
$script:mockFixed = $false
$script:mockMsr = [pscustomobject]@{
    PartitionNumber = 1; Offset = [UInt64]17408; Size = [UInt64]16777216
    GptType = '{e3c9e316-0b5c-4db8-817d-f92df00215ae}'; MbrType = ''
}
$script:calls = [System.Collections.Generic.List[string]]::new()
function Get-Disk { [CmdletBinding()] param([int]$Number) return $script:mockDisk }
function Get-Partition {
    [CmdletBinding()] param([int]$DiskNumber,[int]$PartitionNumber)
    if ($PSBoundParameters.ContainsKey('PartitionNumber')) {
        return $script:mockParts | Where-Object PartitionNumber -eq $PartitionNumber
    }
    return $script:mockParts
}
# Volume roots are plain fixture folders, so the writer reads them like real volumes.
$dataRoot = Join-Path $root 'volume-data'
$espRoot = Join-Path $root 'volume-esp'
$null = New-Item -ItemType Directory -Path $dataRoot, $espRoot
$script:mockDataVolume = [pscustomobject]@{ FileSystem = 'NTFS'; FileSystemLabel = 'CRISPAWN'; Path = $dataRoot + '\' }
$script:mockEspVolume = [pscustomobject]@{ FileSystem = 'FAT32'; FileSystemLabel = 'CRISPAWN'; Path = $espRoot + '\' }
function Get-Volume { [CmdletBinding()] param($Partition, $InputObject)
    switch ([string]$Partition.GptType) {
        '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}' { return $script:mockEspVolume }
        '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}' { return $script:mockDataVolume }
        default { return $null }
    }
}
function Get-CimInstance { [CmdletBinding()] param([string]$ClassName) return [pscustomobject]@{
    DeviceID = $script:mockDataVolume.Path; DirtyBitSet = $script:mockDirty
} }
function Clear-Disk {
    [CmdletBinding(SupportsShouldProcess=$true)] param([int]$Number,[switch]$RemoveData,[switch]$RemoveOEM)
    $script:calls.Add('clear')
    $script:mockParts = @()
}
function Initialize-Disk {
    [CmdletBinding()] param([int]$Number,[string]$PartitionStyle)
    if ($script:mockDisk.PartitionStyle -ne 'RAW') { throw 'Mock disk is already initialized.' }
    $script:calls.Add('initialize')
    $script:mockDisk.PartitionStyle = $PartitionStyle
    if ($script:mockFixed) { $script:mockParts = @($script:mockMsr) }
}
function Set-Disk {
    [CmdletBinding()] param([int]$Number,[string]$PartitionStyle)
    if ($script:mockDisk.PartitionStyle -ne 'MBR' -or $script:mockParts.Count -ne 0) { throw 'Mock disk cannot be converted.' }
    $script:calls.Add('convert')
    $script:mockDisk.PartitionStyle = $PartitionStyle
    if ($script:mockFixed) { $script:mockParts = @($script:mockMsr) }
}
function New-Partition {
    [CmdletBinding()] param([int]$DiskNumber,[UInt64]$Size,[switch]$UseMaximumSize,[string]$GptType)
    $script:calls.Add('partition')
    $number = $script:mockParts.Count + 1
    $part = [pscustomobject]@{
        PartitionNumber = $number
        Offset = if ($UseMaximumSize) { [UInt64]269484032 } else { [UInt64]1048576 }
        Size = if ($UseMaximumSize) { [UInt64]63000000000 } else { $Size }
        GptType = $GptType; MbrType = ''
    }
    $script:mockParts = @($script:mockParts) + @($part)
    return $part
}
function Format-Volume {
    [CmdletBinding(SupportsShouldProcess=$true)] param($Partition,[string]$FileSystem,[string]$NewFileSystemLabel)
    $script:calls.Add('format')
}
$result = . $helper -RequestPath $requestPath -Preflight
if ($result -ne 'USB_PREFLIGHT_OK') { throw 'Raw USB preflight failed.' }
if ($script:calls.Count -ne 0) { throw 'Raw preflight mutated a disk.' }
$script:mockDisk.PartitionStyle = 'GPT'
$esp = [pscustomobject]@{
    PartitionNumber = 1; Offset = [UInt64]1048576; Size = [UInt64]268435456
    GptType = '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'; MbrType = ''
}
$script:mockParts = @($esp)
$request.layout_stamp = 'GPT|1:1048576:268435456:{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}:'
$request | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $requestPath -Encoding UTF8
$result = . $helper -RequestPath $requestPath -Preflight
if ($result -ne 'USB_PREFLIGHT_OK') { throw 'Partially initialized USB preflight failed.' }
if ($script:calls.Count -ne 0) { throw 'GPT preflight mutated a disk.' }
Initialize-SelectedUsb
if ($script:calls.Contains('initialize') -or $script:calls.Contains('convert') -or !$script:calls.Contains('clear')) {
    throw 'Partially initialized GPT disk used the wrong initialization path.'
}
$null = Assert-Target
$script:calls.Clear()
$script:mockParts = @()
$request.layout_stamp = 'GPT|'
$request | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $requestPath -Encoding UTF8
$result = . $helper -RequestPath $requestPath -Preflight
if ($result -ne 'USB_PREFLIGHT_OK') { throw 'Empty GPT USB preflight failed.' }
Initialize-SelectedUsb
if ($script:calls.Contains('clear') -or $script:calls.Contains('initialize') -or $script:calls.Contains('convert')) {
    throw 'Empty GPT disk was unnecessarily initialized.'
}
$null = Assert-Target
$script:calls.Clear()
$script:mockParts = @()
$script:mockDisk.PartitionStyle = 'RAW'
$request.layout_stamp = 'RAW|'
$request | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $requestPath -Encoding UTF8
$result = . $helper -RequestPath $requestPath -Preflight
if ($result -ne 'USB_PREFLIGHT_OK') { throw 'Raw USB second preflight failed.' }
Initialize-SelectedUsb
if (!$script:calls.Contains('initialize') -or $script:calls.Contains('clear')) { throw 'RAW disk initialization path failed.' }
$null = Assert-Target
$script:calls.Clear()
$script:mockParts = @()
$script:mockDisk.PartitionStyle = 'MBR'
$request.layout_stamp = 'MBR|'
$request | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $requestPath -Encoding UTF8
$result = . $helper -RequestPath $requestPath -Preflight
if ($result -ne 'USB_PREFLIGHT_OK') { throw 'MBR USB preflight failed.' }
Initialize-SelectedUsb
if (!$script:calls.Contains('convert') -or $script:calls.Contains('initialize')) { throw 'MBR conversion path failed.' }
$null = Assert-Target
$script:calls.Clear()
$script:mockDisk.PartitionStyle = 'GPT'
$data = [pscustomobject]@{
    PartitionNumber = 2; Offset = [UInt64]269484032; Size = [UInt64]63000000000
    GptType = '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}'; MbrType = ''
}
$script:mockParts = @($esp,$data)
$request.initialize = $false
$request.layout_stamp = 'GPT|1:1048576:268435456:{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}:|2:269484032:63000000000:{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}:'
$request | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $requestPath -Encoding UTF8
$result = . $helper -RequestPath $requestPath -Preflight
if ($result -ne 'USB_PREFLIGHT_OK') { throw 'Prepared USB preflight failed.' }
if (Get-DataVolumeDirty) { throw 'Clean USB was reported dirty.' }
$script:mockDirty = $true
if (!(Get-DataVolumeDirty)) { throw 'Dirty USB was reported clean.' }
$script:mockDirty = $null
try {
    $null = Get-DataVolumeDirty
    throw 'Unknown NTFS dirty state was accepted.'
} catch {
    if ($_.Exception.Message -eq 'Unknown NTFS dirty state was accepted.') { throw }
}
$script:mockDirty = $false
$request.initialize = $true
$request | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $requestPath -Encoding UTF8
try {
    $null = . $helper -RequestPath $requestPath -Preflight
    throw 'Reinitializing a CRISPAWN disk without the erase flag was accepted.'
} catch {
    if ($_.Exception.Message -notlike 'USB_CRISPAWN_DATA_PRESENT:*') { throw }
}
$request.erase_crispawn_data = $true
$request | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $requestPath -Encoding UTF8
$result = . $helper -RequestPath $requestPath -Preflight
if ($result -ne 'USB_PREFLIGHT_OK') { throw 'Prepared USB reinitialization preflight failed.' }
$request.erase_crispawn_data = $false
$request.initialize = $false
$request | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $requestPath -Encoding UTF8
$script:mockDisk.SerialNumber = 'CHANGED'
try {
    $null = . $helper -RequestPath $requestPath -Preflight
    throw 'Changed USB identity was accepted.'
} catch {
    if ($_.Exception.Message -eq 'Changed USB identity was accepted.') { throw }
}
$script:mockDisk.SerialNumber = 'USB-SERIAL'
$mount = Join-Path $root 'esp'
$null = New-Item -ItemType Directory -Path $mount
$legacyIso = Join-Path $mount ('crispawn-' + $hash.Substring(0,12) + '.iso')
Copy-Item -LiteralPath $iso -Destination $legacyIso
[IO.File]::WriteAllBytes((Join-Path $mount 'perfect-backup.iso'), [byte[]](9,8,7))
if ((Install-BootIso $mount) -cne 'crispawn.iso' -or
    (FileHash (Join-Path $mount 'crispawn.iso')) -cne $hash -or
    (Test-Path -LiteralPath $legacyIso) -or
    (Test-Path -LiteralPath (Join-Path $mount 'perfect-backup.iso')) -or
    (Test-Path -LiteralPath (Join-Path $mount 'crispawn-install-pending.iso'))) {
    throw 'Boot ISO replacement did not match the LiveOS path.'
}
$updatedIso = Join-Path $root 'updated.iso'
[IO.File]::WriteAllBytes($updatedIso, [byte[]](4,5,6,7))
$request.iso = $updatedIso
$request.iso_sha256 = (Get-FileHash -LiteralPath $updatedIso -Algorithm SHA256).Hash.ToLowerInvariant()
$null = Install-BootIso $mount
if ((FileHash (Join-Path $mount 'crispawn.iso')) -cne $request.iso_sha256) {
    throw 'Boot ISO update did not replace the previous version.'
}
# ESP settings files override the ISO's embedded settings; the writer removes them.
foreach ($name in @('crispawn-config.json','perfect-backup.json')) {
    [IO.File]::WriteAllText((Join-Path $mount $name), '{}')
}
$removed = @(Remove-EspSettings $mount)
if (($removed -join ',') -cne 'crispawn-config.json,perfect-backup.json' -or
    (Test-Path -LiteralPath (Join-Path $mount 'crispawn-config.json')) -or
    (Test-Path -LiteralPath (Join-Path $mount 'perfect-backup.json')) -or
    !(Test-Path -LiteralPath (Join-Path $mount 'crispawn.iso'))) {
    throw 'ESP settings override was not removed.'
}
if (@(Remove-EspSettings $mount).Count -ne 0) { throw 'Removing absent ESP settings reported a file.' }
# Requests carrying ESP settings are no longer accepted.
$plainRequest = $request
$configured = [ordered]@{}
foreach ($property in $request.PSObject.Properties) { $configured[$property.Name] = $property.Value }
$configured.config_path = Join-Path $report 'live-config.json'
$configured.config_sha256 = '0' * 64
$configured | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $requestPath -Encoding UTF8
try {
    $null = . $helper -RequestPath $requestPath -Preflight
    throw 'A request with ESP settings was accepted.'
} catch {
    if ($_.Exception.Message -ne 'Invalid Builder USB request.') { throw }
}
# The dot-sourced helper replaced $request with the rejected one.
$request = $plainRequest
$request | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $requestPath -Encoding UTF8
# Fixed USB disk (HDD/SSD): Windows adds an MSR when it initializes GPT.
$request.iso = $iso
$request.iso_sha256 = $hash
$request.initialize = $true
$request.layout_stamp = 'RAW|'
$request | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $requestPath -Encoding UTF8
$script:mockFixed = $true
$script:mockParts = @()
$script:mockDisk.PartitionStyle = 'RAW'
$script:calls.Clear()
$result = . $helper -RequestPath $requestPath -Preflight
if ($result -ne 'USB_PREFLIGHT_OK') { throw 'Fixed USB preflight failed.' }
Initialize-SelectedUsb
if (!$script:calls.Contains('initialize') -or $script:mockParts.Count -ne 3) { throw 'Fixed USB initialization path failed.' }
$null = Assert-Target
if ($script:targetEsp.PartitionNumber -ne 2 -or $script:targetData.PartitionNumber -ne 3) {
    throw 'ESP and data partitions were not found after the MSR.'
}
if (Get-DataVolumeDirty) { throw 'Fixed USB data volume was reported dirty.' }
$request.initialize = $false
$request.layout_stamp = 'GPT|' + (($script:mockParts | ForEach-Object {
    [string]$_.PartitionNumber + ':' + [string]$_.Offset + ':' + [string]$_.Size + ':' + [string]$_.GptType + ':' + [string]$_.MbrType
}) -join '|')
$request | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $requestPath -Encoding UTF8
$result = . $helper -RequestPath $requestPath -Preflight
if ($result -ne 'USB_PREFLIGHT_OK') { throw 'Prepared fixed USB preflight failed.' }
# An MSR anywhere but first, or an oversized one, is not the CRISPAWN layout.
foreach ($bad in @(
    @($script:mockParts[1], $script:mockParts[0], $script:mockParts[2]),
    @(([pscustomobject]@{ PartitionNumber = 1; Offset = [UInt64]17408; Size = [UInt64]1073741824
        GptType = '{e3c9e316-0b5c-4db8-817d-f92df00215ae}'; MbrType = '' }), $script:mockParts[1], $script:mockParts[2]))) {
    $number = 0
    $script:mockParts = @($bad | ForEach-Object { $number++; $c = $_.PSObject.Copy(); $c.PartitionNumber = $number; $c })
    $request.layout_stamp = 'GPT|' + (($script:mockParts | ForEach-Object {
        [string]$_.PartitionNumber + ':' + [string]$_.Offset + ':' + [string]$_.Size + ':' + [string]$_.GptType + ':' + [string]$_.MbrType
    }) -join '|')
    $request | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $requestPath -Encoding UTF8
    try {
        $null = . $helper -RequestPath $requestPath -Preflight
        throw 'Invalid MSR layout was accepted.'
    } catch {
        if ($_.Exception.Message -ne 'USB is not the prepared CRISPAWN layout.') { throw }
    }
}
# Erase guard: a disk holding CRISPAWN data is never cleared without the explicit erase flag.
$script:mockFixed = $false
$extraPart = [pscustomobject]@{
    PartitionNumber = 3; Offset = [UInt64]63269484032; Size = [UInt64]700000000
    GptType = '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}'; MbrType = '' }
$script:mockParts = @($esp, $data, $extraPart)
function Set-MockLayoutRequest {
    $request.layout_stamp = 'GPT|' + (($script:mockParts | ForEach-Object {
        [string]$_.PartitionNumber + ':' + [string]$_.Offset + ':' + [string]$_.Size + ':' + [string]$_.GptType + ':' + [string]$_.MbrType
    }) -join '|')
    $request | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $requestPath -Encoding UTF8
}
function Assert-EraseRefused([string]$case) {
    Set-MockLayoutRequest
    try {
        $null = . $helper -RequestPath $requestPath -Preflight
        throw "Erase guard accepted: $case"
    } catch {
        if ($_.Exception.Message -notlike 'USB_CRISPAWN_DATA_PRESENT:*') { throw }
    }
}
$request.initialize = $true
$request.erase_crispawn_data = $false
$null = New-Item -ItemType Directory -Path (Join-Path $dataRoot 'crispawn\backups') -Force
Assert-EraseRefused 'extra partition, CRISPAWN label'
$script:mockDataVolume.FileSystemLabel = 'Backup3TB'
Assert-EraseRefused 'renamed label with crispawn directory'
Remove-Item -LiteralPath (Join-Path $dataRoot 'crispawn') -Recurse -Force
# Untrusted-backup markers are backup data: a disk holding only markers is not erased either.
$null = New-Item -ItemType Directory -Path (Join-Path $dataRoot 'crispawn\untrusted') -Force
[IO.File]::WriteAllText((Join-Path $dataRoot 'crispawn\untrusted\00-NTFS_VERIFY_FAILED.json'), '{}')
Assert-EraseRefused 'renamed label with only untrusted-backup markers'
Remove-Item -LiteralPath (Join-Path $dataRoot 'crispawn') -Recurse -Force
$null = New-Item -ItemType Directory -Path (Join-Path $dataRoot 'perfect-backup')
Assert-EraseRefused 'renamed label with legacy directory'
Remove-Item -LiteralPath (Join-Path $dataRoot 'perfect-backup') -Recurse -Force
$script:mockDataVolume.Path = (Join-Path $root 'unreadable-volume') + '\'
Assert-EraseRefused 'unreadable NTFS volume'
$script:mockDataVolume.Path = $dataRoot + '\'
$savedVolume = $script:mockDataVolume
$script:mockDataVolume = $null
Assert-EraseRefused 'data partition without volume information'
$script:mockDataVolume = $savedVolume
[IO.File]::WriteAllText((Join-Path $dataRoot 'photos.txt'), 'not CRISPAWN')
Set-MockLayoutRequest
$result = . $helper -RequestPath $requestPath -Preflight
if ($result -ne 'USB_PREFLIGHT_OK') { throw 'A non-CRISPAWN NTFS disk could not be initialized.' }
$script:calls.Clear()
Initialize-SelectedUsb
if (!$script:calls.Contains('clear')) { throw 'Non-CRISPAWN NTFS disk was not cleared.' }
Remove-Item -LiteralPath (Join-Path $dataRoot 'photos.txt')
$script:mockDataVolume.FileSystemLabel = 'CRISPAWN'
$script:mockParts = @($esp, $data, $extraPart)
$request.erase_crispawn_data = $true
Set-MockLayoutRequest
$result = . $helper -RequestPath $requestPath -Preflight
if ($result -ne 'USB_PREFLIGHT_OK') { throw 'Explicit reinitialization was refused.' }
$request.erase_crispawn_data = $false

# Full boot ISO update of a prepared disk. Junctions to fixture folders stand in for mounted volumes.
$script:mockParts = @($esp, $data)
$script:mockSerial = [UInt64]0x0823EF177FA29146
$script:mockFatSerial = [UInt32]0x727D50FB
function Add-PartitionAccessPath { [CmdletBinding()] param([int]$DiskNumber,[int]$PartitionNumber,[string]$AccessPath)
    $script:calls.Add('mount:' + $PartitionNumber)
    $target = if ($PartitionNumber -eq $script:targetData.PartitionNumber) { $dataRoot } else { $espRoot }
    [IO.Directory]::Delete($AccessPath)
    $null = New-Item -ItemType Junction -Path $AccessPath -Target $target
}
function Remove-PartitionAccessPath { [CmdletBinding()] param([int]$DiskNumber,[int]$PartitionNumber,[string]$AccessPath)
    $script:calls.Add('unmount:' + $PartitionNumber)
    [IO.Directory]::Delete($AccessPath)
}
function Set-Volume { [CmdletBinding()] param($InputObject,[string]$NewFileSystemLabel)
    $script:calls.Add('label:' + $NewFileSystemLabel)
    $script:mockDataVolume.FileSystemLabel = $NewFileSystemLabel
}
# Volumes are flushed and dismounted after a successful write; a volume in use is only flushed.
function Write-VolumeCache { [CmdletBinding()] param([string[]]$Path) $script:calls.Add('flush:' + ($Path -join ',')) }
$script:mockInUse = @()
$mockDismount = {
    param([string]$volumePath)
    $script:calls.Add('dismount:' + $volumePath)
    return $volumePath -notin $script:mockInUse
}
$mockReadSector = {
    param([UInt64]$offset)
    $null = Assert-Target
    $bytes = New-Object byte[] 512
    if ($offset -eq $script:targetEsp.Offset) {
        [Text.Encoding]::ASCII.GetBytes('FAT32   ').CopyTo($bytes, 82)
        [BitConverter]::GetBytes($script:mockFatSerial).CopyTo($bytes, 67)
    } elseif ($offset -eq $script:targetData.Offset) {
        [Text.Encoding]::ASCII.GetBytes('NTFS    ').CopyTo($bytes, 3)
        [BitConverter]::GetBytes($script:mockSerial).CopyTo($bytes, 72)
    } else { throw 'Unexpected sector read.' }
    return ,$bytes
}
$backupFiles = @('crispawn\backups\2026-11-01-pc1\part-000.img', 'crispawn\backups\2026-11-01-pc1\manifest.json',
    'crispawn\backups\2026-11-20-pc2\part-000.img')
# CRISPAWN untrusted-backup markers (crispawn\untrusted\<session>-NTFS_VERIFY_FAILED.json):
# one names its own session, one names only another session's archive folder, one is malformed.
# The first is the engine's own marker (contract schema 1), inline so a release package runs it.
$markedSession = '7f3c2a9e4b1d4c8f9a0e6b5d4c3b2a19'
$engineMarker = '{"archives":["crispawn/backups/7f3c2a9e4b1d4c8f9a0e6b5d4c3b2a19-00"],"created_unix_ms":"1795800000000",' +
    '"failures":["crispawn/logs/7f3c2a9e4b1d4c8f9a0e6b5d4c3b2a19-complete-52efa18f/events-000000.jsonl: last 4 KiB differ (zero tail?)"],' +
    '"files_checked":41,"kind":"crispawn.ntfs_verify_failed","schema_version":1,"session_id":"7f3c2a9e4b1d4c8f9a0e6b5d4c3b2a19"}' + "`n"
$sha = [Security.Cryptography.SHA256]::Create()
$engineMarkerSha = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($engineMarker))).Replace('-','').ToLowerInvariant()
$sha.Dispose()
if ($engineMarkerSha -cne '7d602e35e50702f0f930d0fc77f85a8a7dca49d931808ec55f1483ea39b221c9') { throw 'The inline engine marker differs from the published fixture.' }
$archiveOnlySession = 'aaaabbbbccccddddeeeeffff00001111'
$archiveOnlySet = '11112222333344445555666677778888-00'
$malformedSession = '99990000aaaabbbbccccddddeeeeffff'
$backupFiles += @("crispawn\backups\$markedSession-00\data\data-000000.pbk",
    "crispawn\backups\$archiveOnlySet\data\data-000000.pbk", "crispawn\backups\$malformedSession-00\data\data-000000.pbk")
foreach ($relative in $backupFiles) {
    $path = Join-Path $dataRoot $relative
    $null = New-Item -ItemType Directory -Path (Split-Path $path) -Force
    [IO.File]::WriteAllBytes($path, [Text.Encoding]::ASCII.GetBytes('backup ' + $relative))
}
$markers = [ordered]@{
    "crispawn\untrusted\$markedSession-NTFS_VERIFY_FAILED.json" = $engineMarker
    "crispawn\untrusted\$archiveOnlySession-NTFS_VERIFY_FAILED.json" = '{"archives":["crispawn/backups/' + $archiveOnlySet +
        '"],"created_unix_ms":"1795800000000","failures":[],"files_checked":2,"kind":"crispawn.ntfs_verify_failed",' +
        '"schema_version":1,"session_id":"' + $archiveOnlySession + '"}' + "`n"
    "crispawn\untrusted\$malformedSession-NTFS_VERIFY_FAILED.json" = '{"schema_version":1,"session_id":'
}
$null = New-Item -ItemType Directory -Path (Join-Path $dataRoot 'crispawn\untrusted') -Force
foreach ($entry in $markers.GetEnumerator()) {
    [IO.File]::WriteAllText((Join-Path $dataRoot $entry.Key), $entry.Value, [Text.UTF8Encoding]::new($false))
}
$backupFiles += @($markers.Keys)
function Get-BackupFixtureState {
    return @($backupFiles | ForEach-Object {
        $item = Get-Item -LiteralPath (Join-Path $dataRoot $_)
        $_ + '|' + $item.Length + '|' + $item.LastWriteTimeUtc.Ticks + '|' + (FileHash $item.FullName)
    }) -join "`n"
}
# Dot-source the writer for a new report directory, then replace its raw sector read.
$writeRun = 0
function New-MockWrite {
    $script:writeRun++
    $runReport = Join-Path $root ('write-' + $script:writeRun)
    $null = New-Item -ItemType Directory -Path $runReport
    $request.report_dir = $runReport
    Set-MockLayoutRequest
    return $runReport
}
$request.initialize = $false
$request.iso = $updatedIso
$request.iso_sha256 = (Get-FileHash -LiteralPath $updatedIso -Algorithm SHA256).Hash.ToLowerInvariant()
$script:mockDataVolume.FileSystemLabel = 'Backup3TB'
$before = Get-BackupFixtureState
[IO.File]::WriteAllText((Join-Path $espRoot 'crispawn-config.json'), '{}')
# GRUB fallback layout (contract grub-fallback v1). The mock serials are the contract's sample
# UUIDs, so the writer must render the sample grub.cfg and marker byte for byte.
function Set-RequestField([string]$name, $value) {
    if ($request -is [Collections.IDictionary]) {
        if ($null -eq $value) { $request.Remove($name) } else { $request[$name] = $value }
    } elseif ($null -eq $value) {
        $request.PSObject.Properties.Remove($name)
    } else {
        $request | Add-Member -NotePropertyName $name -NotePropertyValue $value -Force
    }
}
function Get-FileBase64([string]$path) { return [Convert]::ToBase64String([IO.File]::ReadAllBytes($path)) }
$grubFixtures = Join-Path $PSScriptRoot 'fixtures\grub-fallback'
$grubTemplatePath = Join-Path $PSScriptRoot '..\crates\builder-core\assets\grub-fallback-v1.cfg.template'
if (!(Test-Path -LiteralPath $grubTemplatePath)) { $grubTemplatePath = Join-Path $PSScriptRoot 'grub-fallback-v1.cfg.template' }
$grubTemplate = [IO.File]::ReadAllText($grubTemplatePath)
$sampleGrub = Get-FileBase64 (Join-Path $grubFixtures 'sample-grub.cfg')
$sampleMarkerName = 'crispawn-media-0823EF177FA29146.id'
$sampleMarker = Get-FileBase64 (Join-Path $grubFixtures ('sample-' + $sampleMarkerName))
$grubPaths = @('EFI\BOOT\grub.cfg','EFI\debian\grub.cfg','boot\grub\grub.cfg')
# Media made by an older Builder: legacy grub.cfg files and a marker of another data volume.
foreach ($grubPath in $grubPaths) {
    $file = Join-Path $espRoot $grubPath
    $null = New-Item -ItemType Directory -Force -Path (Split-Path $file)
    [IO.File]::WriteAllText($file, "legacy`n")
}
[IO.File]::WriteAllText((Join-Path $espRoot 'crispawn-media-1111111111111111.id'), 'stale')
Set-RequestField 'grub_template' $grubTemplate
$runReport = New-MockWrite
$result = . $helper -RequestPath $requestPath -Preflight
if ($result -ne 'USB_PREFLIGHT_OK') { throw 'Renamed prepared USB preflight failed.' }
Set-Item -Path function:Read-Sector -Value $mockReadSector
Set-Item -Path function:Dismount-UsbVolume -Value $mockDismount
$script:calls.Clear()
$script:mockInUse = @($script:mockEspVolume.Path)
Invoke-UsbWrite
$written = Get-Content -LiteralPath (Join-Path $runReport 'result.json') -Raw | ConvertFrom-Json
$destructive = @($script:calls | Where-Object { $_ -in @('clear','initialize','convert','partition','format') })
if ($destructive.Count -ne 0) { throw ('Boot ISO update changed the partition table: ' + ($destructive -join ',')) }
if ((Get-BackupFixtureState) -cne $before) { throw 'Boot ISO update changed backup files.' }
if ((FileHash (Join-Path $espRoot 'crispawn.iso')) -cne $request.iso_sha256) { throw 'Boot ISO update did not write the ISO.' }
$preservation = $written.ntfs_preservation
if (!$written.ntfs_preserved -or !$preservation.verified -or
    $preservation.partition_offset -ne $data.Offset -or $preservation.partition_bytes -ne $data.Size -or
    $preservation.volume_serial -cne '0823EF177FA29146' -or $preservation.backup_count -ne 5 -or
    (@($preservation.backups) -join ',') -cne "$archiveOnlySet,2026-11-01-pc1,2026-11-20-pc2,$markedSession-00,$malformedSession-00" -or
    $preservation.entry_count -ne 14 -or $preservation.untrusted_entry_count -ne 3 -or
    $preservation.previous_volume_label -cne 'Backup3TB' -or
    (@($written.removed_esp_settings) -join ',') -cne 'crispawn-config.json') {
    throw 'result.json does not record the preserved NTFS state.'
}
# The backup inventory in result.json marks each set named by a marker, with the marker file.
$expectedSets = @(
    "$archiveOnlySet|True|$archiveOnlySession-NTFS_VERIFY_FAILED.json",
    '2026-11-01-pc1|False|',
    '2026-11-20-pc2|False|',
    "$markedSession-00|True|$markedSession-NTFS_VERIFY_FAILED.json",
    "$malformedSession-00|True|$malformedSession-NTFS_VERIFY_FAILED.json"
) -join "`n"
$actualSets = @($preservation.backup_sets | ForEach-Object {
    $_.name + '|' + $_.untrusted + '|' + (@($_.markers) -join ',')
}) -join "`n"
if ($actualSets -cne $expectedSets -or $preservation.untrusted_backup_count -ne 3) {
    throw "result.json backup inventory does not mark the untrusted sets:`n$actualSets"
}
$warnings = @($preservation.marker_warnings)
if ($warnings.Count -ne 1 -or !$warnings[0].StartsWith("$malformedSession-NTFS_VERIFY_FAILED.json: ") -or
    @($preservation.untrusted_markers).Count -ne 3) {
    throw 'A malformed untrusted-backup marker was not reported with a warning.'
}
if ($script:mockDataVolume.FileSystemLabel -cne 'CRISPAWN' -or !$script:calls.Contains('label:CRISPAWN')) {
    throw 'The renamed data volume label was not restored.'
}
$closed = $written.volumes_closed
if ($closed.esp -cne 'flushed' -or $closed.data -cne 'dismounted' -or
    !$script:calls.Contains('flush:' + $script:mockEspVolume.Path) -or !$script:calls.Contains('flush:' + $script:mockDataVolume.Path) -or
    !$script:calls.Contains('dismount:' + $script:mockDataVolume.Path)) {
    throw 'The written volumes were not flushed and dismounted for removal.'
}
$script:mockInUse = @()
# The ISO-only update rewrote all three grub.cfg files and left exactly the sample marker.
foreach ($grubPath in $grubPaths) {
    if ((Get-FileBase64 (Join-Path $espRoot $grubPath)) -cne $sampleGrub) { throw "The fallback grub.cfg differs from the contract sample: $grubPath" }
}
$mediaMarkers = @(Get-ChildItem -LiteralPath $espRoot -File | Where-Object { $_.Name -like 'crispawn-media-*.id' })
if ($mediaMarkers.Count -ne 1 -or $mediaMarkers[0].Name -cne $sampleMarkerName -or (Get-FileBase64 $mediaMarkers[0].FullName) -cne $sampleMarker) {
    throw 'The media marker differs from the contract sample, or a stale marker remained.'
}
if ($written.grub_layout -cne 'fallback_v1' -or $written.media_marker -cne $sampleMarkerName) {
    throw 'result.json does not record the fallback GRUB layout.'
}
if ($written.ntfs_dirty -ne $false -or $written.ntfs_dirty_after -ne $false -or @($written.warnings).Count -ne 0 -or
    (Get-Content -LiteralPath (Join-Path $runReport 'result.json') -Raw) -notmatch '"warnings":\s*\[\s*\]') {
    throw 'result.json of a clean update records an NTFS dirty warning.'
}
# An ISO that does not declare the fallback keeps the legacy grub.cfg.
Set-RequestField 'grub_template' $null
$runReport = New-MockWrite
$null = . $helper -RequestPath $requestPath -Preflight
Set-Item -Path function:Read-Sector -Value $mockReadSector
Set-Item -Path function:Dismount-UsbVolume -Value $mockDismount
Invoke-UsbWrite
$written = Get-Content -LiteralPath (Join-Path $runReport 'result.json') -Raw | ConvertFrom-Json
$legacyCfg = [IO.File]::ReadAllText((Join-Path $espRoot 'EFI\debian\grub.cfg'))
$legacyCopies = @($grubPaths | ForEach-Object { Get-FileBase64 (Join-Path $espRoot $_) } | Sort-Object -Unique)
if ($written.grub_layout -cne 'legacy' -or $null -ne $written.media_marker -or $legacyCopies.Count -ne 1 -or
    !$legacyCfg.Contains('search --no-floppy --fs-uuid --set=pbroot 727D-50FB') -or $legacyCfg.Contains('crispawn-media-')) {
    throw 'An ISO without the GRUB fallback capability did not keep the legacy grub.cfg.'
}
# ISO-only on a dirty data volume: the update writes only the ESP, proceeds with a warning,
# keeps the backups, and leaves the dirty mark for CRISPAWN's own check.
$before = Get-BackupFixtureState
$script:mockDirty = $true
$runReport = New-MockWrite
$null = . $helper -RequestPath $requestPath -Preflight
Set-Item -Path function:Read-Sector -Value $mockReadSector
Set-Item -Path function:Dismount-UsbVolume -Value $mockDismount
$script:calls.Clear()
Invoke-UsbWrite
$rawResult = Get-Content -LiteralPath (Join-Path $runReport 'result.json') -Raw
$written = $rawResult | ConvertFrom-Json
if ($written.ntfs_dirty -ne $true -or $written.ntfs_dirty_after -ne $true -or
    $rawResult -notmatch '"warnings":\s*\[\s*"USB_NTFS_DIRTY_CONTINUED"\s*\]' -or
    !$written.ntfs_preserved -or !$written.ntfs_preservation.verified -or
    (Get-BackupFixtureState) -cne $before -or
    @($script:calls | Where-Object { $_ -like 'label:*' -or $_ -in @('clear','initialize','convert','partition','format') }).Count -ne 0 -or
    (FileHash (Join-Path $espRoot 'crispawn.iso')) -cne $request.iso_sha256) {
    throw "ISO-only update on a dirty data volume did not proceed with the warning:`n$rawResult"
}
# A dirty data volume that the update would have to change (here its label) is not written.
$script:mockDataVolume.FileSystemLabel = 'Backup3TB'
$runReport = New-MockWrite
$null = . $helper -RequestPath $requestPath -Preflight
Set-Item -Path function:Read-Sector -Value $mockReadSector
Set-Item -Path function:Dismount-UsbVolume -Value $mockDismount
$script:calls.Clear()
try {
    Invoke-UsbWrite
    throw 'A dirty data volume was relabeled.'
} catch {
    if ($_.Exception.Message -notlike 'USB_NTFS_DIRTY:*set the label CRISPAWN*') { throw }
}
if ($script:mockDataVolume.FileSystemLabel -cne 'Backup3TB' -or @($script:calls | Where-Object { $_ -like 'label:*' }).Count -ne 0 -or
    (Test-Path -LiteralPath (Join-Path $runReport 'result.json')) -or $script:calls.Contains('mount:' + $script:targetEsp.PartitionNumber)) {
    throw 'A blocked dirty update changed the USB or wrote result.json.'
}
$script:mockDataVolume.FileSystemLabel = 'CRISPAWN'
# A clean data volume that becomes dirty during the update still stops it.
$script:mockDirty = $false
$runReport = New-MockWrite
$null = . $helper -RequestPath $requestPath -Preflight
Set-Item -Path function:Read-Sector -Value $mockReadSector
Set-Item -Path function:Dismount-UsbVolume -Value $mockDismount
Set-Item -Path function:Start-Sleep -Value { param($Milliseconds) }
$originalDirtyInstall = ${function:Install-BootIso}
Set-Item -Path function:Install-BootIso -Value {
    param([string]$mount)
    $script:mockDirty = $true
    return & $originalDirtyInstall $mount
}
try {
    Invoke-UsbWrite
    throw 'A data volume that became dirty during the update was accepted.'
} catch {
    if ($_.Exception.Message -notlike 'USB_NTFS_DIRTY:*became dirty during writing*') { throw }
}
if (Test-Path -LiteralPath (Join-Path $runReport 'result.json')) { throw 'A failed update wrote result.json.' }
Remove-Item -Path function:Start-Sleep
$script:mockDirty = $false
# A backup file that changes during the update stops the write before result.json.
$request.iso = $iso
$request.iso_sha256 = $hash
$runReport = New-MockWrite
$null = . $helper -RequestPath $requestPath -Preflight
Set-Item -Path function:Read-Sector -Value $mockReadSector
Set-Item -Path function:Dismount-UsbVolume -Value $mockDismount
$originalInstall = ${function:Install-BootIso}
Set-Item -Path function:Install-BootIso -Value {
    param([string]$mount)
    [IO.File]::WriteAllBytes((Join-Path $dataRoot 'crispawn\backups\2026-11-20-pc2\part-000.img'), [byte[]](0))
    return & $originalInstall $mount
}
try {
    Invoke-UsbWrite
    throw 'A changed backup listing was accepted.'
} catch {
    if ($_.Exception.Message -notlike 'USB_NTFS_CHANGED:*') { throw }
}
if (Test-Path -LiteralPath (Join-Path $runReport 'result.json')) { throw 'A failed update wrote result.json.' }
if (@(Get-ChildItem -LiteralPath $runReport -Force | Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint }).Count -ne 0) {
    throw 'A failed update left a volume mounted.'
}
# Markers are kept like backups: a marker rewritten with the same size, or removed, during
# the update stops the write before result.json.
$markerPath = Join-Path $dataRoot "crispawn\untrusted\$markedSession-NTFS_VERIFY_FAILED.json"
$markerText = [IO.File]::ReadAllText($markerPath)
$markerChanges = @(
    { [IO.File]::WriteAllText($markerPath, $markerText.Replace('"files_checked":41', '"files_checked":42'), [Text.UTF8Encoding]::new($false)) },
    { Remove-Item -LiteralPath $markerPath }
)
foreach ($change in $markerChanges) {
    $runReport = New-MockWrite
    $null = . $helper -RequestPath $requestPath -Preflight
    Set-Item -Path function:Read-Sector -Value $mockReadSector
    Set-Item -Path function:Dismount-UsbVolume -Value $mockDismount
    $script:markerChange = $change
    Set-Item -Path function:Install-BootIso -Value {
        param([string]$mount)
        & $script:markerChange
        return & $originalInstall $mount
    }
    try {
        Invoke-UsbWrite
        throw 'A changed untrusted-backup marker was accepted.'
    } catch {
        if ($_.Exception.Message -notlike 'USB_NTFS_CHANGED:*untrusted*') { throw }
    }
    if (Test-Path -LiteralPath (Join-Path $runReport 'result.json')) { throw 'A failed update wrote result.json.' }
    [IO.File]::WriteAllText($markerPath, $markerText, [Text.UTF8Encoding]::new($false))
}
# Keep the fixtures only when a check fails, for inspection.
Remove-Item -LiteralPath $preflightFixtureRoot -Recurse -Force
Write-Output 'USB writer preflight mock passed.'
