# SPDX-License-Identifier: Apache-2.0
#
# Plan task B5: record store timings, peak RSS and disk use for the four states
# the plan names -- no cache, warm cache, first open, repeated query -- so the
# cost of strict validation (M1 C1) is measured instead of assumed.
#
# Each row is a real process invocation. Peak RSS comes from the process object
# of that invocation, not from this script.
#
#   powershell.exe -NoProfile -File bench-store.ps1
#   powershell.exe -NoProfile -File bench-store.ps1 -Nodes 500000
param(
    [int]$Nodes = 50000,
    [string]$Out = '',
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
if (-not (Test-Path $cli)) { Write-Host "bench-store: build first (missing $cli)"; exit 2 }

$root = Join-Path $env:TEMP ('holo-bench-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $root | Out-Null

# Windows command-line quoting for one argument (we never embed double quotes).
function Quote-Arg([string]$value) {
    if ($value -match '[\s"]') { return '"' + $value.Replace('"', '\"') + '"' }
    return $value
}

# One invocation, measured: elapsed ms, sampled peak RSS, exit code.
# Arguments are built here rather than through Start-Process so the exit code
# is the real exit code of the CLI, not PowerShell's.
function Measure-Cli {
    param([string]$Label, [string[]]$Arguments)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $cli
    $psi.Arguments = (($Arguments | ForEach-Object { Quote-Arg $_ }) -join ' ')
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.WorkingDirectory = $root
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $p = [System.Diagnostics.Process]::Start($psi)
    $sampled = 0
    while (-not $p.HasExited) {
        # Read the peak from a fresh OS snapshot. The Process object created by
        # Start() caches its first reading, so polling it reports a constant.
        $live = Get-Process -Id $p.Id -ErrorAction SilentlyContinue
        if ($live -and $live.PeakWorkingSet64 -gt $sampled) { $sampled = $live.PeakWorkingSet64 }
        Start-Sleep -Milliseconds 10
    }
    $stdout = $p.StandardOutput.ReadToEnd()
    $stderr = $p.StandardError.ReadToEnd()
    $sw.Stop()
    $peak = $sampled
    return [pscustomobject]@{
        Label = $Label
        Ms = [math]::Round($sw.Elapsed.TotalMilliseconds, 1)
        PeakMb = [math]::Round($peak / 1MB, 1)
        Code = $p.ExitCode
        Output = ($stdout + $stderr).Trim()
    }
}

function Format-Row($row) {
    return ("{0,-46} {1,9:N1} ms {2,8:N1} MB  exit={3}" -f $row.Label, $row.Ms, $row.PeakMb, $row.Code)
}

$rows = New-Object System.Collections.Generic.List[object]
try {
    # Fixture: one line per node, a searchable ASCII token plus CJK-ish filler.
    # Written directly so the harness does not depend on the code under test.
    $store = Join-Path $root 'store'
    New-Item -ItemType Directory -Force -Path $store | Out-Null
    $nodesPath = Join-Path $store 'nodes.jsonl'
    $writer = New-Object System.IO.StreamWriter($nodesPath, $false, (New-Object System.Text.UTF8Encoding($false)))
    try {
        $writer.NewLine = "`n"
        for ($i = 0; $i -lt $Nodes; $i++) {
            $writer.WriteLine(('{{"id":"n{0}","type":"doc","props":{{"text":"alpha beta gamma ordinary page {1} unique{0}"}}}}' -f $i, ($i % 97)))
        }
    }
    finally { $writer.Dispose() }
    $fixtureBytes = (Get-Item $nodesPath).Length

    $hitToken = 'unique' + [int]($Nodes / 2)
    $sqlMatch = "SELECT id FROM nodes WHERE MATCH('$hitToken')"

    # 1. No cache: first open, no index/ directory at all.
    $rows.Add((Measure-Cli 'no cache: store-stat (first open)' @('store-stat', $store)))

    # 2. Repeat the same open: OS file cache is warm, still no derived index.
    $rows.Add((Measure-Cli 'no cache: store-stat (repeat open)' @('store-stat', $store)))

    # 3. Build the text index (the one-time cost).
    $rows.Add((Measure-Cli 'build: store-text-index' @('store-text-index', $store, 'text')))
    $indexBytes = 0
    $indexDir = Join-Path $store 'index'
    if (Test-Path $indexDir) {
        $indexBytes = (Get-ChildItem $indexDir -Recurse -File | Measure-Object -Property Length -Sum).Sum
    }

    # 4. First open with an index present: strict validation hashes the source.
    $rows.Add((Measure-Cli 'warm cache: store-stat (validates digest)' @('store-stat', $store)))

    # 5. Repeat open: same work, warm OS cache.
    $rows.Add((Measure-Cli 'warm cache: store-stat (repeat)' @('store-stat', $store)))

    # 6. Repeated query through the index.
    $rows.Add((Measure-Cli 'query: sql MATCH' @('sql', $store, $sqlMatch)))
    $rows.Add((Measure-Cli 'query: sql MATCH (repeat)' @('sql', $store, $sqlMatch)))
    $rows.Add((Measure-Cli 'query: store-find' @('store-find', $store, 'text', $hitToken)))

    # 7. An edited source makes the index stale: the open must notice and MATCH
    #    must scan. This is the correctness cost the plan accepted.
    $raw = [System.IO.File]::ReadAllBytes($nodesPath)
    $rawText = [System.Text.Encoding]::UTF8.GetString($raw)
    $renamed = 'uniquX' + [int]($Nodes / 2)
    $rawText = $rawText.Replace($hitToken, $renamed)
    [System.IO.File]::WriteAllBytes($nodesPath, (New-Object System.Text.UTF8Encoding($false)).GetBytes($rawText))
    $sqlStale = "SELECT id FROM nodes WHERE MATCH('$renamed')"
    $rows.Add((Measure-Cli 'stale index: sql MATCH falls back to scan' @('sql', $store, $sqlStale)))

    Write-Host '== bench-store =='
    Write-Host ("fixture: {0} nodes, {1:N0} bytes; index: {2:N0} bytes; disk temp root: {3}" -f
        $Nodes, $fixtureBytes, $indexBytes, $root)
    Write-Host ("shell: {0} {1}, native mode: {2}" -f $PSVersionTable.PSEdition, $PSVersionTable.PSVersion, $(
        if ($PSVersionTable.PSVersion -ge [version]'7.3' -and $PSNativeCommandArgumentPassing) { $PSNativeCommandArgumentPassing } else { 'Legacy' }))
    foreach ($row in $rows) { Write-Host (Format-Row $row) }

    if (-not [string]::IsNullOrWhiteSpace($Out)) {
        $lines = New-Object System.Collections.Generic.List[string]
        $lines.Add(("nodes={0} bytes={1} index_bytes={2}" -f $Nodes, $fixtureBytes, $indexBytes))
        foreach ($row in $rows) { $lines.Add((Format-Row $row)) }
        $lines | Set-Content -Path $Out -Encoding UTF8
        Write-Host ("wrote {0}" -f $Out)
    }

    $bad = @($rows | Where-Object { $_.Code -ne 0 })
    if ($bad.Count -gt 0) {
        Write-Host ("bench-store: {0} invocation(s) failed" -f $bad.Count)
        foreach ($row in $bad) { Write-Host ("  {0}: {1}" -f $row.Label, $row.Output) }
        exit 1
    }
}
finally {
    Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host 'bench-store: ok'
exit 0
