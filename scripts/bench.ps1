# SPDX-License-Identifier: Apache-2.0
# Data-plane baseline runner.
#
#   scripts/bench.ps1            measure and print
#   scripts/bench.ps1 -Check     measure and compare with bench-baseline.json
#   scripts/bench.ps1 -Update    measure and rewrite the baseline
#
# The comparison tolerates BENCH_THRESHOLD_PERCENT noise (single run on a
# shared machine); it is a guard against silent regressions, not a benchmark
# suite.
param(
    [switch]$Check,
    [switch]$Update,
    [string]$Baseline = ''
)

$ErrorActionPreference = 'Stop'

$dev = Split-Path -Parent $PSScriptRoot
$root = Split-Path -Parent (Split-Path -Parent $dev)
$pagedRepo = Join-Path $root 'repos\holotheca-driver-paged'
$textRepo = Join-Path $root 'repos\holotheca-query-text'
$coreRepo = Join-Path $root 'repos\holotheca-core'
$unit = Join-Path $dev 'fixtures\unit-demo'
$work = Join-Path $root '.work'
$threshold = 25.0

if ($Baseline -eq '') {
    $Baseline = Join-Path $dev 'bench-baseline.json'
}

Push-Location $pagedRepo
try { & zig build -Doptimize=ReleaseFast } finally { Pop-Location }
Push-Location $textRepo
try { & zig build -Doptimize=ReleaseFast } finally { Pop-Location }
Push-Location $coreRepo
try { & zig build bench } finally { Pop-Location }

$bench = Join-Path $coreRepo 'zig-out\bin\holo-bench.exe'
$paged = Join-Path $pagedRepo 'zig-out\bin\paged.dll'
$text = Join-Path $textRepo 'zig-out\bin\text.dll'

$output = (& $bench $unit $paged $text 2>&1 | Out-String)
if ($LASTEXITCODE -ne 0) {
    Write-Host $output
    throw 'benchmark failed'
}
Write-Host $output.Trim()

$pageMatch = [regex]::Match($output, 'get_page:.*?->\s*(\d+)\s*ns/op')
$filterMatch = [regex]::Match($output, 'filter:.*?->\s*(\d+)\s*ns/op,\s*([\d.]+)\s*MiB/s')
if (-not $pageMatch.Success -or -not $filterMatch.Success) {
    throw 'could not parse benchmark output'
}
$measured = [ordered]@{
    date          = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd')
    zig           = (& zig version).Trim()
    build         = 'ReleaseFast'
    get_page_ns   = [int]$pageMatch.Groups[1].Value
    filter_ns     = [int]$filterMatch.Groups[1].Value
    filter_mib_s  = [double]$filterMatch.Groups[2].Value
}

$result = [ordered]@{
    schema    = 1
    timestamp = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    threshold_percent = $threshold
    measured  = $measured
    ok        = $true
    checks    = @()
}

if ($Update) {
    if (-not (Test-Path $work)) { New-Item -ItemType Directory -Path $work | Out-Null }
    $measured | ConvertTo-Json -Depth 4 | Set-Content -Path $Baseline -Encoding UTF8
    Write-Host ("bench: baseline written to {0}" -f $Baseline)
}
elseif ($Check) {
    if (-not (Test-Path $Baseline)) {
        throw ("no baseline at {0}; run scripts/bench.ps1 -Update first" -f $Baseline)
    }
    $reference = Get-Content $Baseline -Raw -Encoding UTF8 | ConvertFrom-Json
    $maxPage = [int]([double]$reference.get_page_ns * (1 + $threshold / 100))
    $minFilter = [double]$reference.filter_mib_s * (1 - $threshold / 100)

    $pageOk = $measured.get_page_ns -le $maxPage
    $filterOk = $measured.filter_mib_s -ge $minFilter
    $result.checks = @(
        [ordered]@{ name = 'get_page_ns'; ok = $pageOk; measured = $measured.get_page_ns; limit = $maxPage },
        [ordered]@{ name = 'filter_mib_s'; ok = $filterOk; measured = $measured.filter_mib_s; limit = [math]::Round($minFilter, 1) }
    )
    $result.ok = $pageOk -and $filterOk
    foreach ($entry in $result.checks) {
        $mark = if ($entry.ok) { 'ok  ' } else { 'FAIL' }
        Write-Host ("  {0} {1}: {2} (limit {3})" -f $mark, $entry.name, $entry.measured, $entry.limit)
    }
}

if (-not (Test-Path $work)) { New-Item -ItemType Directory -Path $work | Out-Null }
$resultPath = Join-Path $work 'bench-result.json'
$result | ConvertTo-Json -Depth 6 | Set-Content -Path $resultPath -Encoding UTF8
Write-Host ("bench: {0}, result: {1}" -f $(if ($result.ok) { 'ok' } else { 'REGRESSED' }), $resultPath)
if (-not $result.ok) {
    exit 1
}
exit 0
