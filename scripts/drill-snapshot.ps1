# SPDX-License-Identifier: Apache-2.0
#
# Migration rehearsal (rework decision 22): migrate a copy, verify the queries on
# the copy BEFORE switching, then rebuild, roll back and reclaim -- checking the
# answers after every step. Nothing here touches user data: the source is a
# temporary fixture and the managed root is a new directory.
#
# ASCII-only source (Windows PowerShell 5.1 decodes BOM-less .ps1 as ANSI).
param(
    [string]$BuildDir = ''
)

$ErrorActionPreference = 'Continue'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$here = $PSScriptRoot
$dev = Split-Path -Parent $here
$repos = Split-Path -Parent $dev
$workspace = Split-Path -Parent $repos
if ([string]::IsNullOrWhiteSpace($BuildDir)) { $BuildDir = Join-Path $workspace '.work\build' }
$cli = Join-Path $BuildDir 'holotheca.exe'
if (-not (Test-Path $cli)) { Write-Host "drill-snapshot: missing $cli"; exit 2 }

$failed = 0
function Check($name, $condition, $detail) {
    if ($condition) { Write-Host "PASS $name" }
    else { Write-Host ("FAIL {0} :: {1}" -f $name, $detail); $script:failed += 1 }
}
function Invoke-Cli([string[]]$Arguments) {
    $out = (& $cli @Arguments 2>&1 | Out-String)
    return @{ Output = $out; Code = $LASTEXITCODE }
}
function Query-Ids([string]$Store, [string]$Token) {
    $r = Invoke-Cli @('sql', $Store, ("SELECT id FROM nodes WHERE MATCH('" + $Token + "')"))
    if ($r.Code -ne 0) { return 'error' }
    $rows = $null
    try { $rows = ($r.Output.Trim() | ConvertFrom-Json) } catch { return 'error' }
    $ids = @()
    foreach ($row in @($rows)) { if ($null -ne $row) { $ids += [string]$row.id } }
    return ($ids -join ',')
}

$root = Join-Path $env:TEMP ('holo-drill-' + [guid]::NewGuid().ToString('N'))
$source = Join-Path $root 'source'
$managed = Join-Path $root 'managed'
New-Item -ItemType Directory -Force -Path $source | Out-Null
try {
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $writer = New-Object System.IO.StreamWriter((Join-Path $source 'nodes.jsonl'), $false, $utf8)
    try {
        $writer.NewLine = "`n"
        for ($i = 0; $i -lt 500; $i++) {
            $text = 'ordinary page'
            if ($i % 50 -eq 0) { $text = 'alpha landmark' }
            $writer.WriteLine(('{{"id":"n{0:d3}","type":"page","props":{{"text":"{1}"}}}}' -f $i, $text))
        }
    }
    finally { $writer.Dispose() }
    [System.IO.File]::WriteAllText((Join-Path $source 'edges.jsonl'),
        ('{"src":"n000","label":"rel","dst":"n050"}' + "`n"), $utf8)
    Invoke-Cli @('store-text-index', $source) | Out-Null

    # 1. Baseline answers on the original directory.
    $before = Query-Ids $source 'alpha'
    Check 'the source answers the baseline query' ($before -ne 'error' -and $before -ne '') $before

    # 2. Migrate, then verify the COPY before pointing anything at it.
    $r = Invoke-Cli @('snapshot', 'import', $source, $managed)
    Check 'the import succeeds' ($r.Code -eq 0) ($r.Code, $r.Output)
    $afterImport = Query-Ids $managed 'alpha'
    Check 'the migrated copy returns the same answers' ($afterImport -eq $before) (
        ("source=" + $before + " managed=" + $afterImport))
    $stat = Invoke-Cli @('store-stat', $managed)
    Check 'the migrated copy keeps the edge' ($stat.Output -match '"edges":1') $stat.Output

    # 3. Rebuild the index in the copy: the answers must not change.
    $r = Invoke-Cli @('snapshot', 'rebuild-index', $managed)
    Check 'the rebuild succeeds' ($r.Code -eq 0) ($r.Code, $r.Output)
    Check 'the rebuild keeps the answers' ((Query-Ids $managed 'alpha') -eq $before) ''

    # 4. Roll back to the first generation: still the same answers.
    $r = Invoke-Cli @('snapshot', 'rollback', $managed, 'gen-0001')
    Check 'the rollback succeeds' ($r.Code -eq 0) ($r.Code, $r.Output)
    Check 'the rollback keeps the answers' ((Query-Ids $managed 'alpha') -eq $before) ''
    Check 'the rolled-back generation verifies' (
        (Invoke-Cli @('snapshot', 'verify', $managed)).Code -eq 0) ''

    # 5. Publish a third generation, then reclaim the oldest (not CURRENT and
    #    not the rollback target).
    $r = Invoke-Cli @('snapshot', 'rebuild-index', $managed)
    Check 'a third generation is published' ($r.Code -eq 0) ($r.Code, $r.Output)
    $preview = $null
    try { $preview = ((Invoke-Cli @('snapshot', 'reclaim', $managed)).Output.Trim() | ConvertFrom-Json) } catch { }
    $candidate = $null
    if ($null -ne $preview) {
        $candidate = @($preview.generations | Where-Object { $_.candidate -eq $true }) | Select-Object -First 1
    }
    Check 'the preview names a reclaim candidate' ($null -ne $candidate) ''
    # The rollback made gen-0001 CURRENT, so publishing gen-0003 records
    # gen-0001 as the real previous generation (FALLBACK). It is the rollback
    # target now; gen-0002 is the reclaimable one.
    $r = Invoke-Cli @('snapshot', 'reclaim', $managed, 'gen-0001')
    Check 'reclaiming the recorded rollback target is refused' ($r.Code -eq 1) ($r.Code, $r.Output)
    $r = Invoke-Cli @('snapshot', 'reclaim', $managed, 'gen-0002')
    Check 'reclaiming an older, unreferenced generation succeeds' ($r.Code -eq 0) ($r.Code, $r.Output)
    Check 'CURRENT survives the reclaim' (
        (Invoke-Cli @('snapshot', 'verify', $managed)).Code -eq 0) ''
    Check 'the answers survive the reclaim' ((Query-Ids $managed 'alpha') -eq $before) ''

    # 6. Interruption: a leftover staging directory must not block a retry.
    $staging = Join-Path $managed '.holosnap/staging/data/index'
    New-Item -ItemType Directory -Force -Path $staging | Out-Null
    [System.IO.File]::WriteAllBytes((Join-Path $staging 'text-0064.bin'), [byte[]](9, 9))
    $r = Invoke-Cli @('snapshot', 'rebuild-index', $managed)
    Check 'a leftover staging directory does not block a retry' ($r.Code -eq 0) ($r.Code, $r.Output)
    Check 'the answers survive the retry' ((Query-Ids $managed 'alpha') -eq $before) ''

    # 7. The migrated store is usable after all of that.
    Check 'the migrated store still verifies' (
        (Invoke-Cli @('snapshot', 'verify', $managed)).Code -eq 0) ''
}
finally {
    Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ("drill-snapshot: {0} failure(s)" -f $failed)
if ($failed -ne 0) { exit 1 }
Write-Host 'drill-snapshot: ok'
exit 0
