# SPDX-License-Identifier: Apache-2.0
#
# WP08 H06 source-pilot benchmark. Runs real Store/Table queries as fresh
# processes and records latency and Win32 peak working set. The default path is
# never changed; this script only measures opt-in pilot arms against baseline.
#
#   pwsh -NoProfile -File repos/holotheca-dev/scripts/bench-source.ps1 `
#     -Cli .work/m45/WP08/attempt-1/build/cli-iter14/out/bin/holotheca.exe `
#     -Cold 3 -Warm 15 -Out .work/m45/WP08/attempt-1/H06/product-bench.tsv
param(
    [Parameter(Mandatory = $true)][string]$Cli,
    [string]$Root = '',
    [int]$Cold = 3,
    [int]$Warm = 15,
    [string]$Out = ''
)
$ErrorActionPreference = 'Stop'
if ([string]::IsNullOrWhiteSpace($Root)) {
    $Root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
}
$Root = (Resolve-Path $Root).Path
$Cli = (Resolve-Path $Cli).Path
if ($Cold -lt 1 -or $Warm -lt 1) { throw 'Cold and Warm must be positive' }

# PROCESS_MEMORY_COUNTERS.PeakWorkingSetSize is the kernel's lifetime peak,
# not a sampling estimate. Keep the helper local to this process.
if (-not ('HoloSourceMem' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class HoloSourceMem {
    [StructLayout(LayoutKind.Sequential)]
    private struct PMC {
        public uint cb; public uint PageFaultCount;
        public UIntPtr PeakWorkingSetSize; public UIntPtr WorkingSetSize;
        public UIntPtr QuotaPeakPagedPoolUsage; public UIntPtr QuotaPagedPoolUsage;
        public UIntPtr QuotaPeakNonPagedPoolUsage; public UIntPtr QuotaNonPagedPoolUsage;
        public UIntPtr PagefileUsage; public UIntPtr PeakPagefileUsage;
    }
    [DllImport("psapi.dll", SetLastError = true)]
    private static extern bool GetProcessMemoryInfo(IntPtr process, ref PMC counters, uint cb);
    public static long PeakWsKib(IntPtr process) {
        PMC c = new PMC(); c.cb = (uint)Marshal.SizeOf(typeof(PMC));
        if (!GetProcessMemoryInfo(process, ref c, c.cb)) return -1;
        return (long)c.PeakWorkingSetSize / 1024;
    }
}
"@
}

function Quote-Arg([string]$value) {
    if ($value -match '[\s"]') { return '"' + $value.Replace('"', '\"') + '"' }
    return $value
}

function Measure-Cli([string[]]$Argv) {
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $Cli
    $psi.Arguments = (($Argv | ForEach-Object { Quote-Arg $_ }) -join ' ')
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $psi.UseShellExecute = $false
    $psi.WorkingDirectory = $Root
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $p = [System.Diagnostics.Process]::Start($psi)
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    $p.WaitForExit()
    $stdout = $outTask.GetAwaiter().GetResult()
    $stderr = $errTask.GetAwaiter().GetResult()
    $peak = [HoloSourceMem]::PeakWsKib($p.Handle)
    $code = $p.ExitCode
    $p.Dispose()
    $sw.Stop()
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($stdout)
    $sha = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
    return [pscustomobject]@{
        ms = [math]::Round($sw.Elapsed.TotalMilliseconds, 3)
        peak_ws_kib = $peak
        exit = $code
        stdout_bytes = $bytes.Length
        stdout_sha256 = $sha
        stderr = $stderr
    }
}

$tableStore = 'data/stores/recipes-rows'
$units = 'data/units'
$store100 = 'data/stores/shenbao-100'
$storeText = 'data/stores/shenbao-text'
$recipeCols = 'SELECT 菜名, 原料, 做法, 出处, 时代, 原文 FROM recipes LIMIT 100'
$joinSql = "SELECT nodes.id, edges.dst FROM nodes JOIN edges ON nodes.id = edges.src WHERE edges.label = 'part_of' LIMIT 5"
$workloads = @(
    @{ Name = 'recipes_filter'; Arm = 'baseline_sql'; Argv = @('sql', $tableStore, '--units', $units, "SELECT 菜名, 时代 FROM recipes WHERE 时代 = '宋' ORDER BY 菜名 LIMIT 20") },
    @{ Name = 'recipes_filter'; Arm = 'pilot_sql'; Argv = @('pilot', 'sql', '--mode', 'pilot', $tableStore, '--units', $units, "SELECT 菜名, 时代 FROM recipes WHERE 时代 = '宋' ORDER BY 菜名 LIMIT 20") },
    @{ Name = 'recipes_scan100'; Arm = 'baseline_sql'; Argv = @('sql', $tableStore, '--units', $units, $recipeCols) },
    @{ Name = 'recipes_scan100'; Arm = 'native_table'; Argv = @('pilot', 'table', 'scan', $tableStore, '--units', $units, 'recipes', '--limit', '100') },
    @{ Name = 'store100_scan'; Arm = 'baseline_sql'; Argv = @('sql', $store100, 'SELECT id, type FROM nodes LIMIT 100') },
    @{ Name = 'store100_scan'; Arm = 'pilot_sql'; Argv = @('pilot', 'sql', '--mode', 'pilot', $store100, 'SELECT id, type FROM nodes LIMIT 100') },
    @{ Name = 'store100_scan'; Arm = 'native_store'; Argv = @('pilot', 'store', 'scan', $store100, '--limit', '100') },
    @{ Name = 'shenbao_join5'; Arm = 'baseline_sql'; Argv = @('sql', $store100, $joinSql) },
    @{ Name = 'shenbao_join5'; Arm = 'pilot_sql'; Argv = @('pilot', 'sql', '--mode', 'pilot', $store100, $joinSql) },
    @{ Name = 'shenbao_match'; Arm = 'baseline_sql'; Argv = @('sql', $storeText, "SELECT id FROM nodes WHERE MATCH('皇帝') LIMIT 20") },
    @{ Name = 'shenbao_match'; Arm = 'pilot_sql'; Argv = @('pilot', 'sql', '--mode', 'pilot', $storeText, "SELECT id FROM nodes WHERE MATCH('皇帝') LIMIT 20") },
    @{ Name = 'shenbao_match_multichar'; Arm = 'baseline_sql'; Argv = @('sql', $storeText, "SELECT id FROM nodes WHERE MATCH('康熙字典') LIMIT 30") },
    @{ Name = 'shenbao_match_multichar'; Arm = 'pilot_sql'; Argv = @('pilot', 'sql', '--mode', 'pilot', $storeText, "SELECT id FROM nodes WHERE MATCH('康熙字典') LIMIT 30") },
    @{ Name = 'shenbao_phrase_scan'; Arm = 'baseline_sql'; Argv = @('sql', $storeText, '--backend', 'scan', "SELECT id FROM nodes WHERE MATCH PHRASE('縮 本') LIMIT 30") },
    @{ Name = 'shenbao_phrase_scan'; Arm = 'pilot_sql'; Argv = @('pilot', 'sql', '--mode', 'pilot', '--backend', 'scan', $storeText, "SELECT id FROM nodes WHERE MATCH PHRASE('縮 本') LIMIT 30") }
)

$results = [System.Collections.Generic.List[object]]::new()
foreach ($w in $workloads) {
    foreach ($phase in @('cold', 'warm')) {
        $count = if ($phase -eq 'cold') { $Cold } else { $Warm }
        for ($i = 1; $i -le $count; $i++) {
            $m = Measure-Cli $w.Argv
            if ($m.exit -ne 0) {
                Write-Host ("{0}/{1}/{2}{3}: exit={4} {5}" -f $w.Name, $w.Arm, $phase, $i, $m.exit, $m.stderr.Trim())
                exit 1
            }
            $results.Add([pscustomobject]@{
                workload = $w.Name; arm = $w.Arm; phase = $phase; sample = $i
                ms = $m.ms; peak_ws_kib = $m.peak_ws_kib; exit = $m.exit
                stdout_bytes = $m.stdout_bytes; stdout_sha256 = $m.stdout_sha256
            })
        }
    }
}

# Arms of each workload are byte-comparable by construction.
$baselineHash = @{}
$mismatch = 0
foreach ($r in $results) {
    if ($r.arm -eq 'baseline_sql') { $baselineHash[$r.workload] = $r.stdout_sha256 }
}
foreach ($r in $results) {
    $r | Add-Member -NotePropertyName result_match -NotePropertyValue ($baselineHash[$r.workload] -eq $r.stdout_sha256)
    if (-not $r.result_match) { $mismatch++ }
}

$cols = @('workload', 'arm', 'phase', 'sample', 'ms', 'peak_ws_kib', 'exit', 'stdout_bytes', 'stdout_sha256', 'result_match')
$lines = [System.Collections.Generic.List[string]]::new()
$lines.Add(($cols -join "`t"))
foreach ($r in $results) {
    $lines.Add((($cols | ForEach-Object { $r.$_ }) -join "`t"))
}
if (-not [string]::IsNullOrWhiteSpace($Out)) {
    $dir = Split-Path -Parent $Out
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [System.IO.File]::WriteAllText($Out, (($lines -join "`n") + "`n"), [System.Text.UTF8Encoding]::new($false))
}
foreach ($g in ($results | Group-Object workload, arm, phase)) {
    $ms = @($g.Group | ForEach-Object ms | Sort-Object)
    $ws = @($g.Group | ForEach-Object peak_ws_kib | Measure-Object -Maximum).Maximum
    $median = $ms[[int][math]::Floor($ms.Count / 2)]
    $p95 = $ms[[math]::Max(0, [int][math]::Ceiling(0.95 * $ms.Count) - 1)]
    Write-Host ("{0,-42} median={1,8:N1} ms p95={2,8:N1} ms peakWS={3,7} KiB" -f $g.Name, $median, $p95, $ws)
}
Write-Host ("bench-source: {0} samples, {1} result mismatch(es)" -f $results.Count, $mismatch)
if ($mismatch -ne 0) { exit 1 }
