# SPDX-License-Identifier: Apache-2.0
# One-command gate for the whole workspace:
#   pins -> per-repo build+test -> assemble -> demo -> conformance -> docs
# This is the thing CI will call; keep it honest and non-interactive.
#
# Modes (WP06/I4):
#   default      small-sample gate: build-each + demo + the full conformance
#                run.ps1 (including the M4 integration script and the WP02-WP05
#                small-sample harnesses). bench-full.ps1 is registered but
#                skipped, so the run does not build the 2.7 GB corpus.
#   -Full        explicit full entry: the same gate with HOLO_RUN_BENCH=1 for
#                conformance/run.ps1, which adds bench-full.ps1 on the real
#                read-only corpus copy. Use this for candidate-level J05 full
#                evidence; it is intentionally never the default.
#
# Every run writes its own log directory. Two shells (or two CI jobs) running
# at once used to share .work\logs\<step>.log and truncate each other's
# evidence; plan task B1 requires each round to be archived separately.
param(
    [string]$LogRoot = '',
    [switch]$Full
)
$ErrorActionPreference = 'Continue'

$dev = Split-Path -Parent $PSScriptRoot        # ...\repos\holotheca-dev
$repos = Split-Path -Parent $dev               # ...\repos
$workspace = Split-Path -Parent $repos         # workspace root
$docs = Join-Path $workspace 'docs'

$failed = 0
$results = New-Object System.Collections.Generic.List[string]
Write-Host ("check-all: mode={0}" -f $(if ($Full) { 'full (explicit HOLO_RUN_BENCH=1)' } else { 'small-sample (bench-full skipped)' }))
if ([string]::IsNullOrWhiteSpace($LogRoot)) {
    $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss')
    $LogRoot = Join-Path $workspace ('.work\logs\{0}-{1}' -f $stamp, $PID)
}
elseif (-not [System.IO.Path]::IsPathRooted($LogRoot)) {
    $LogRoot = Join-Path $workspace $LogRoot
}
$logDir = $LogRoot
if (-not (Test-Path $logDir)) {
    New-Item -ItemType Directory -Path $logDir -Force | Out-Null
}

function Invoke-Step([string]$name, [string]$scriptPath) {
    Write-Host ""
    Write-Host ("== {0} ==" -f $name)
    $logPath = Join-Path $logDir ($name + '.log')
    & $scriptPath *>&1 | Tee-Object -FilePath $logPath | Out-Host
    if ($LASTEXITCODE -ne 0) {
        $script:results.Add(("FAIL  {0}" -f $name))
        $script:failed++
    }
    else {
        $script:results.Add(("ok    {0}" -f $name))
    }
}

Invoke-Step 'pins' (Join-Path $PSScriptRoot 'check-pins.ps1')
Invoke-Step 'contract' (Join-Path $PSScriptRoot 'check-contract.ps1')
Invoke-Step 'build-each' (Join-Path $PSScriptRoot 'build-each.ps1')
Invoke-Step 'demo' (Join-Path $PSScriptRoot 'demo.ps1')
# R4: plugins.lock bindings are verified against the actual DLL bytes, never
# trusted or masked.
Invoke-Step 'plugin-lock' (Join-Path $repos 'holotheca-conformance\tests\plugin-lock.ps1')
$priorBench = $env:HOLO_RUN_BENCH
if ($Full) { $env:HOLO_RUN_BENCH = '1' }
Invoke-Step 'conformance' (Join-Path $repos 'holotheca-conformance\run.ps1')
if ($Full) {
    if ($null -eq $priorBench) { Remove-Item Env:HOLO_RUN_BENCH -ErrorAction SilentlyContinue }
    else { $env:HOLO_RUN_BENCH = $priorBench }
}
# Plan tasks R1 (native argument packaging) and C4 (search offset semantics):
# separate steps so each has its own pass/fail line and log.
Invoke-Step 'conformance-args' (Join-Path $repos 'holotheca-conformance\tests\native-args.ps1')
Invoke-Step 'search-offsets' (Join-Path $repos 'holotheca-conformance\tests\search-offsets.ps1')
# Independent-audit regression (2026-12-14 M3 C1 first round): read-window
# boundaries, CRLF across blocks, binary stdout, v1 multi-block records and
# read amplification, migrated from the audit's counterexamples.
Invoke-Step 'stream-regressions' (Join-Path $repos 'holotheca-conformance\tests\stream-regressions.ps1')
Invoke-Step 'index-freshness' (Join-Path $repos 'holotheca-conformance\tests\index-freshness.ps1')
Invoke-Step 'snapshot-cli' (Join-Path $repos 'holotheca-conformance\tests\snapshot-cli.ps1')
# Independent-audit regression (2026-12-13-m2-independent-audit.md): identity,
# declared-file, damaged-index, publish-continuity and concurrency cases.
Invoke-Step 'snapshot-integrity' (Join-Path $repos 'holotheca-conformance\tests\snapshot-integrity.ps1')
# Relative plugin paths (rework item 15): the loader resolves a path-like
# argument against the working directory instead of the DLL search order.
Invoke-Step 'plugin-paths' (Join-Path $repos 'holotheca-conformance\tests\plugin-paths.ps1')
# Migration / rollback / reclaim rehearsal (rework decision 22).
Invoke-Step 'drill-snapshot' (Join-Path $dev 'scripts\drill-snapshot.ps1')

$docsCheck = Join-Path $docs 'scripts\check-docs.ps1'
if (Test-Path $docsCheck) {
    Invoke-Step 'docs' $docsCheck
}
else {
    $results.Add('skip  docs (holotheca-selfdocs not checked out)')
}

Write-Host ""
Write-Host '== summary =='
foreach ($line in $results) { Write-Host $line }
Write-Host ("logs: {0}" -f $logDir)

# Count what this run actually executed, from its own logs (no second run).
$assertions = 0
foreach ($logName in 'build-each', 'plugin-lock', 'conformance', 'conformance-args', 'search-offsets', 'stream-regressions', 'index-freshness', 'snapshot-cli', 'snapshot-integrity', 'plugin-paths', 'drill-snapshot') {
    $logPath = Join-Path $logDir ($logName + '.log')
    if (Test-Path $logPath) {
        $assertions += (Get-Content $logPath -Encoding UTF8 |
            Where-Object { $_ -match '^PASS ' } | Measure-Object).Count
    }
}
Write-Host ("counts: {0} PASS line(s) in this run (per-repo incl. spec/sdk: scripts/count-tests.ps1)" -f $assertions)

if ($failed -ne 0) {
    Write-Host ("check-all: {0} step(s) failed" -f $failed)
    exit 1
}
Write-Host 'check-all: ok'
exit 0
