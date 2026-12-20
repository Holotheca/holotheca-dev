# SPDX-License-Identifier: Apache-2.0
#
# Determinism rehearsal for R4 (rework decision 21).
#
# R4 itself must run from a COMMIT: check-cold.ps1 clones the pinned commits, so
# until the change set is committed its result says nothing about this work.
# This script retires the technical risk in advance: it builds the deliverable
# set twice with fully cold Zig caches and compares every artifact digest. If the
# two builds differ, R4 would fail for a reason that has nothing to do with
# commits, and that must be known before the commit is made.
#
# This is NOT R4 evidence. It never writes a manifest and never claims a release.
#
# ASCII-only source (Windows PowerShell 5.1 decodes BOM-less .ps1 as ANSI).
param(
    [string]$OutDir = '',
    [switch]$KeepArtifacts
)

$ErrorActionPreference = 'Continue'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$dev = Split-Path -Parent $PSScriptRoot
$root = Split-Path -Parent (Split-Path -Parent $dev)
$build = Join-Path $root '.work\build'
if ([string]::IsNullOrWhiteSpace($OutDir)) { $OutDir = Join-Path $root '.work\r4-rehearsal' }

. (Join-Path $PSScriptRoot 'release-common.ps1')

$failed = 0
function Check($name, $condition, $detail) {
    if ($condition) { Write-Host "PASS $name" }
    else { Write-Host ("FAIL {0} :: {1}" -f $name, $detail); $script:failed += 1 }
}

function Get-DigestMap([string]$Directory) {
    $map = @{}
    if (-not (Test-Path $Directory)) { return $map }
    foreach ($file in (Get-ChildItem $Directory -Recurse -File)) {
        $relative = $file.FullName.Substring($Directory.Length).TrimStart('\', '/').Replace('\', '/')
        $detail = Get-HolothecaArtifactDigest -Path $file.FullName -Canonical -Detailed
        $entry = [ordered]@{
            raw            = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLower()
            identity       = 'raw (delivery identity)'
            canonical      = $detail.sha256
            normalizations = @($detail.normalizations)
        }
        if ($relative -eq 'plugins.lock') {
            $lock = Test-HolothecaPluginLock -LockPath $file.FullName
            $entry.lock_status = $lock.status
            if ($lock.status -eq 'verified') {
                $entry.canonical = Get-HolothecaPluginLockStructure -LockPath $file.FullName
            }
            else {
                $entry.canonical = 'unverified'
            }
        }
        $map[$relative] = $entry
    }
    return $map
}

function Reset-Build {
    if (Test-Path $build) { Remove-Item $build -Recurse -Force }
    foreach ($repo in (Get-ChildItem (Join-Path $root 'repos') -Directory)) {
        foreach ($name in '.zig-cache', 'zig-out') {
            $path = Join-Path $repo.FullName $name
            if (Test-Path $path) { Remove-Item $path -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }
}

function Invoke-Build([string]$Label) {
    Write-Host ("-- build {0}: cold caches --" -f $Label)
    Reset-Build
    $out = (& (Join-Path $PSScriptRoot 'build.ps1') 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0) { Write-Host $out; return $false }
    $lock = (& (Join-Path $PSScriptRoot 'write-lock.ps1') 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0) { Write-Host $lock; return $false }
    return $true
}

if (Test-Path $OutDir) { Remove-Item $OutDir -Recurse -Force }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$dirA = Join-Path $OutDir 'a'
$dirB = Join-Path $OutDir 'b'

Check 'rehearsal: the first cold build succeeds' (Invoke-Build 'A') ''
if (Test-Path $build) { Copy-Item $build $dirA -Recurse -Force }

Check 'rehearsal: the second cold build succeeds' (Invoke-Build 'B') ''
if (Test-Path $build) { Copy-Item $build $dirB -Recurse -Force }

$mapA = Get-DigestMap $dirA
$mapB = Get-DigestMap $dirB
Check 'rehearsal: both builds produced artifacts' ($mapA.Count -gt 0 -and $mapB.Count -gt 0) (
    ("a={0} b={1}" -f $mapA.Count, $mapB.Count))
Check 'rehearsal: both builds produced the same file set' (
    (@($mapA.Keys | Sort-Object) -join ',') -eq (@($mapB.Keys | Sort-Object) -join ',')) ''
$differ = @()
$rawOnly = @()
foreach ($name in ($mapA.Keys | Sort-Object)) {
    if (-not $mapB.ContainsKey($name)) { $differ += ("{0} (missing in B)" -f $name); continue }
    if ($mapA[$name].canonical -ne $mapB[$name].canonical) {
        $differ += ("{0} content differs ({1} vs {2})" -f $name,
            $mapA[$name].canonical.Substring(0, 12), $mapB[$name].canonical.Substring(0, 12))
    }
    elseif ($mapA[$name].raw -ne $mapB[$name].raw) {
        $rawOnly += $name
    }
}
Check 'rehearsal: every artifact is content-identical across the two builds' (
    $differ.Count -eq 0) ($differ -join '; ')
if ($rawOnly.Count -gt 0) {
    Write-Host ("NOTE build identity only (named COFF timestamp / RSDS GUID+PDB path), same content: {0}" -f ($rawOnly -join ', '))
    Write-Host '     raw digests still differ and remain the delivery identity; the canonical'
    Write-Host '     digest only answers "is the same code being built?".'
}
$lockA = $mapA['plugins.lock']
$lockB = $mapB['plugins.lock']
if ($null -ne $lockA -and $null -ne $lockB) {
    Check 'rehearsal: both plugins.lock copies verified against their own DLLs' (
        $lockA.lock_status -eq 'verified' -and $lockB.lock_status -eq 'verified') (
        ('{0} / {1}' -f $lockA.lock_status, $lockB.lock_status))
}

if (-not $KeepArtifacts -and (Test-Path $OutDir) -and $differ.Count -eq 0) {
    Remove-Item $OutDir -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ("rehearse-two-builds: {0} failure(s)" -f $failed)
if ($failed -ne 0) {
    Write-Host ("  artifacts kept in {0}" -f $OutDir)
    exit 1
}
Write-Host 'rehearse-two-builds: ok (rehearsal only -- R4 still requires a commit)'
exit 0
