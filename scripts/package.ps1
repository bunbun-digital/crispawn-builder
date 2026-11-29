# Copyright (c) 2026 bunbun-digital and contributors. SPDX-License-Identifier: Apache-2.0
<#
.SYNOPSIS
Builds release binaries and packages the CRISPAWN Builder community edition.

.DESCRIPTION
Builds the UI and the release desktop and CLI executables with the toolchain pinned in
rust-toolchain.toml, runs the core tests, stages the package, signs the executables
through an optional hook, records SHA-256 digests in manifest.json, and runs the USB
writer preflight test from inside the package. The preflight test mocks every storage
cmdlet; this script never accesses or changes a physical disk.

.PARAMETER Destination
Directory that receives crispawn-builder-oss-<UTC>-<commit>\ and LATEST.json.
Defaults to build\package in the repository. A UNC path such as \\server\share\dir works.
The package is built and verified under build\package-staging first, then copied to
<name>.partial in the destination, verified again, and renamed. A failed run leaves
no incomplete package under its final name, and LATEST.json changes only at the end.

.PARAMETER SkipLatest
Do not write LATEST.json, for a trial run against a shared folder.

.PARAMETER SignScript
Optional PowerShell script called once per executable as `& SignScript -Path EXE`.
It must sign the file in place (for example with signtool and a timestamp). Without it,
or when it leaves a file unsigned, the script warns and continues. A file whose
signature is present but not valid stops packaging.

.PARAMETER AllowDirty
Package even when the working tree has uncommitted changes. The manifest records it.
#>
[CmdletBinding()]
param(
    [string]$Destination,
    [string]$SignScript,
    [switch]$AllowDirty,
    [switch]$SkipNpmCi,
    [switch]$SkipLatest
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
# ProviderPath is the plain file system path. Resolve-Path's .Path keeps the
# "Microsoft.PowerShell.Core\FileSystem::" prefix for UNC paths, which
# powershell.exe -File and other programs reject.
function Get-FullPath([string]$path) { return (Resolve-Path -LiteralPath $path).ProviderPath }
$repo = Get-FullPath (Join-Path $PSScriptRoot '..')
$cargo = Join-Path $env:USERPROFILE '.cargo\bin\cargo.exe'
if (!(Test-Path -LiteralPath $cargo)) { $cargo = 'cargo' }
if (!$Destination) { $Destination = Join-Path $repo 'build\package' }
# Relative paths are taken from the caller's directory, before Push-Location changes it.
if (![IO.Path]::IsPathRooted($Destination)) { $Destination = Join-Path $PWD.ProviderPath $Destination }
if ($SignScript) {
    if (!(Test-Path -LiteralPath $SignScript -PathType Leaf)) { throw "Sign script not found: $SignScript" }
    $SignScript = Get-FullPath $SignScript
}

function Invoke-Step([string]$name, [scriptblock]$command) {
    Write-Host "==> $name"
    & $command
    if ($LASTEXITCODE -ne 0) { throw "$name failed with exit code $LASTEXITCODE." }
}

Push-Location $repo
try {
    $commit = (git rev-parse HEAD).Trim()
    $short = $commit.Substring(0, 7)
    $branch = (git rev-parse --abbrev-ref HEAD).Trim()
    if ($branch -eq 'HEAD') { $branch = $null }
    $dirty = [bool](git status --porcelain)
    if ($dirty -and !$AllowDirty) { throw 'The working tree has uncommitted changes. Commit them or pass -AllowDirty.' }

    # Cargo reads rust-toolchain.toml; do not pass +stable or another toolchain here.
    if (!$SkipNpmCi) { Invoke-Step 'npm ci' { npm ci } }
    Invoke-Step 'npm run build' { npm run build }
    Invoke-Step 'cargo test' { & $cargo test --locked -p crispawn-builder-core }
    Invoke-Step 'cargo build desktop (release)' { & $cargo build --release --locked -p crispawn-builder-desktop --features custom-protocol }
    Invoke-Step 'cargo build CLI (release)' { & $cargo build --release --locked -p crispawn-builder-core }
    $toolchain = (& $cargo --version).Trim()

    $created = [DateTime]::UtcNow
    $name = 'crispawn-builder-oss-' + $created.ToString("yyyyMMdd'T'HHmmss'Z'") + "-$short"
    $null = New-Item -ItemType Directory -Path $Destination -Force
    $destinationRoot = Get-FullPath $Destination
    $final = Join-Path $destinationRoot $name
    $partial = "$final.partial"
    foreach ($path in @($final, $partial)) {
        if (Test-Path -LiteralPath $path) { throw "Package directory already exists: $path" }
    }
    # Build and verify on this PC; the destination only receives a finished package.
    $stagingRoot = Join-Path $repo 'build\package-staging'
    $null = New-Item -ItemType Directory -Path $stagingRoot -Force
    $package = Join-Path $stagingRoot $name
    if (Test-Path -LiteralPath $package) { throw "Staging directory already exists: $package" }
    $null = New-Item -ItemType Directory -Path $package

    # The desktop executable embeds the UI (custom-protocol), so build\ui is not shipped.
    $executables = @('crispawn-builder-desktop.exe', 'crispawn-builder.exe')
    foreach ($exe in $executables) { Copy-Item -LiteralPath (Join-Path $repo "build\rust\release\$exe") -Destination $package }
    foreach ($doc in @('README.md', 'README.ja.md', 'BUILDING.md', 'CONTRIBUTING.md', 'LICENSE', 'NOTICE')) {
        Copy-Item -LiteralPath (Join-Path $repo $doc) -Destination $package
    }
    Copy-Item -LiteralPath (Join-Path $repo 'assets\crispawn') -Destination (Join-Path $package 'assets') -Recurse
    $tests = Join-Path $package 'tests'
    $null = New-Item -ItemType Directory -Path $tests
    Copy-Item -LiteralPath (Join-Path $repo 'tests\usb-writer-preflight.ps1') -Destination $tests
    Copy-Item -LiteralPath (Join-Path $repo 'crates\builder-core\src\usb_writer.ps1') -Destination $tests
    # The preflight renders the GRUB fallback template and compares it with the contract samples.
    Copy-Item -LiteralPath (Join-Path $repo 'crates\builder-core\assets\grub-fallback-v1.cfg.template') -Destination $tests
    $grubFixtures = Join-Path $tests 'fixtures\grub-fallback'
    $null = New-Item -ItemType Directory -Path $grubFixtures
    Copy-Item -Path (Join-Path $repo 'tests\fixtures\grub-fallback\*') -Destination $grubFixtures

    # Sign before hashing so the manifest describes the files as shipped.
    $signatures = [ordered]@{}
    foreach ($exe in $executables) {
        $path = Join-Path $package $exe
        if ($SignScript) {
            Write-Host "==> sign $exe"
            & $SignScript -Path $path
        }
        $signature = Get-AuthenticodeSignature -LiteralPath $path
        if ($signature.Status -eq 'NotSigned') {
            Write-Warning "$exe is not signed. Windows SmartScreen may warn users. Packaging continues."
        } elseif ($signature.Status -ne 'Valid') {
            throw "$exe has an invalid signature: $($signature.Status) $($signature.StatusMessage)"
        }
        $signatures[$exe] = [ordered]@{
            status = [string]$signature.Status
            signer = if ($signature.SignerCertificate) { $signature.SignerCertificate.Subject } else { $null }
            thumbprint = if ($signature.SignerCertificate) { $signature.SignerCertificate.Thumbprint } else { $null }
            timestamped = [bool]$signature.TimeStamperCertificate
        }
    }

    Write-Host '==> preflight test inside the package'
    $preflight = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $tests 'usb-writer-preflight.ps1')
    if ($LASTEXITCODE -ne 0 -or ($preflight -join "`n") -notmatch 'USB writer preflight mock passed\.') {
        throw "Packaged USB writer preflight test failed: $preflight"
    }

    $files = @(Get-ChildItem -LiteralPath $package -Recurse -File | Sort-Object FullName | ForEach-Object {
        [ordered]@{
            path = $_.FullName.Substring($package.Length + 1).Replace('\', '/')
            bytes = $_.Length
            sha256 = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        }
    })
    $utf8 = New-Object Text.UTF8Encoding $false
    $manifest = [ordered]@{
        repository = 'bunbun-digital/crispawn-builder'
        commit = $commit
        dirty = $dirty
        profile = 'release'
        toolchain = $toolchain
        created_utc = $created.ToString('o')
        signatures = $signatures
        files = $files
    }
    [IO.File]::WriteAllText((Join-Path $package 'manifest.json'), ($manifest | ConvertTo-Json -Depth 6), $utf8)

    function Assert-PackageFiles([string]$root) {
        $expected = @($files | ForEach-Object { $_.path }) + @('manifest.json') | Sort-Object
        $present = @(Get-ChildItem -LiteralPath $root -Recurse -File | ForEach-Object {
            $_.FullName.Substring($root.Length + 1).Replace('\', '/')
        } | Sort-Object)
        if (($present -join "`n") -cne ($expected -join "`n")) { throw "Package file list differs from the manifest: $root" }
        foreach ($file in $files) {
            $actual = (Get-FileHash -LiteralPath (Join-Path $root $file.path) -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($actual -ne $file.sha256) { throw "Package file differs from the manifest: $root\$($file.path)" }
        }
    }
    # Re-read every file against the manifest, here and again at the destination.
    Assert-PackageFiles $package
    Write-Host "==> copy to $final"
    try {
        Copy-Item -LiteralPath $package -Destination $partial -Recurse
        Assert-PackageFiles $partial
        Rename-Item -LiteralPath $partial -NewName $name
    } catch {
        if (Test-Path -LiteralPath $partial) { Remove-Item -LiteralPath $partial -Recurse -Force }
        throw
    }
    Assert-PackageFiles $final
    Remove-Item -LiteralPath $package -Recurse -Force
    $latest = [ordered]@{
        repository = 'bunbun-digital/crispawn-builder'
        commit = $commit
        branch = $branch
        package = $name
        gui = 'crispawn-builder-desktop.exe'
        cli = 'crispawn-builder.exe'
        signed = @($signatures.Values | Where-Object { $_.status -eq 'Valid' }).Count -eq $executables.Count
        verified_utc = [DateTime]::UtcNow.ToString('o')
        verified_files = $files.Count
    }
    if ($SkipLatest) {
        Write-Host 'LATEST.json not written (-SkipLatest).'
    } else {
        # Write beside it first, so readers never see a partly written LATEST.json.
        $latestPath = Join-Path $destinationRoot 'LATEST.json'
        $pendingLatest = "$latestPath.pending"
        [IO.File]::WriteAllText($pendingLatest, ($latest | ConvertTo-Json), $utf8)
        Move-Item -LiteralPath $pendingLatest -Destination $latestPath -Force
    }
    Write-Host "Package created: $final ($($files.Count) files)"
} finally {
    Pop-Location
}
