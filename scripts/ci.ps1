# SPDX-License-Identifier: Apache-2.0
# Platform-neutral CI entry point. Any runner (GitHub Actions, Gitea, Jenkins,
# a bare machine) calls this script; it does not assume a CI vendor.
#
#   1. reads the expected zig version and ABI from repos.yaml
#   2. verifies the local zig matches exactly
#   3. runs check-all (or check-release with -Release)
#   4. writes .work/ci-summary.json and exits non-zero on failure
#
# -Full (with check-all) is the explicit full entry: it passes -Full to
# check-all.ps1, which runs bench-full.ps1 on the real corpus copy via
# HOLO_RUN_BENCH=1. Without -Full the small-sample gate is used.
param([switch]$Release, [switch]$Full)

$ErrorActionPreference = 'Stop'

$dev = Split-Path -Parent $PSScriptRoot
$root = Split-Path -Parent (Split-Path -Parent $dev)
$pinFile = Join-Path $dev 'repos.yaml'
$work = Join-Path $root '.work'

if (-not (Test-Path $pinFile)) {
    throw "repos.yaml not found at $pinFile"
}
$yaml = Get-Content $pinFile -Raw -Encoding UTF8
if ($yaml -notmatch '(?m)^zig:\s*(\S+)') {
    throw 'repos.yaml does not declare a zig version'
}
$expectedZig = $Matches[1]
$abi = if ($yaml -match '(?m)^abi:\s*(\d+)') { $Matches[1] } else { 'unknown' }

$zig = Get-Command zig -ErrorAction SilentlyContinue
if (-not $zig) {
    $candidate = Join-Path $env:USERPROFILE ".zvm\$expectedZig\zig.exe"
    if (Test-Path $candidate) {
        $zig = Get-Item $candidate
    }
}
if (-not $zig) {
    throw "zig not found; install zig $expectedZig (repos.yaml) or put it on PATH"
}
$actualZig = (& $zig.Source version).Trim()

$started = Get-Date
$steps = @()
$ok = $true

$toolchainOk = ($actualZig -eq $expectedZig)
$steps += [ordered]@{
    name   = 'toolchain'
    ok     = $toolchainOk
    detail = "zig $actualZig (want $expectedZig), abi $abi"
}
if (-not $toolchainOk) {
    $ok = $false
}

if ($ok) {
    $gateName = if ($Release) { 'check-release.ps1' } else { 'check-all.ps1' }
    $gatePath = Join-Path $dev "scripts\$gateName"
    Write-Host ("ci: running {0}" -f $gateName)
    if ($Full -and -not $Release) { $output = & $gatePath -Full 2>&1 | Out-String }
    else { $output = & $gatePath 2>&1 | Out-String }
    $gateOk = ($LASTEXITCODE -eq 0)
    if ($gateOk) {
        $steps += [ordered]@{ name = $gateName; ok = $true; detail = 'ok' }
    }
    else {
        $tail = ($output -split "`r?`n" | Where-Object { $_ -ne '' } | Select-Object -Last 5) -join ' / '
        $steps += [ordered]@{ name = $gateName; ok = $false; detail = $tail }
        $ok = $false
        Write-Host $output
    }
}

$duration = [int]((Get-Date) - $started).TotalSeconds
$summary = [ordered]@{
    schema           = 1
    timestamp        = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    gate             = if ($Release) { 'release' } elseif ($Full) { 'all-full' } else { 'all' }
    ok               = $ok
    zig              = $actualZig
    expected_zig     = $expectedZig
    abi              = $abi
    duration_seconds = $duration
    steps            = $steps
}

if (-not (Test-Path $work)) {
    New-Item -ItemType Directory -Path $work | Out-Null
}
$summaryPath = Join-Path $work 'ci-summary.json'
$summary | ConvertTo-Json -Depth 6 | Set-Content -Path $summaryPath -Encoding UTF8

foreach ($step in $steps) {
    $mark = if ($step.ok) { 'ok  ' } else { 'FAIL' }
    Write-Host ("  {0} {1}: {2}" -f $mark, $step.name, $step.detail)
}
Write-Host ("ci: {0} ({1}s), summary: {2}" -f $(if ($ok) { 'ok' } else { 'FAILED' }), $duration, $summaryPath)

if (-not $ok) {
    exit 1
}
exit 0
