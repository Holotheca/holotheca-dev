# SPDX-License-Identifier: Apache-2.0
# Stress the unit generation switch: many processes replace CURRENT at once.
# Verifies the claim "CURRENT is always a valid generation, never half-written"
# under contention, and that no CURRENT.tmp is left behind.
#
# Usage: scripts/stress-switch.ps1 [-Switches 40]
param([int]$Switches = 40)

$ErrorActionPreference = 'Continue'

$dev = Split-Path -Parent $PSScriptRoot
$root = Split-Path -Parent (Split-Path -Parent $dev)
$build = Join-Path $root '.work\build'
$cli = Join-Path $build 'holotheca.exe'
$paged = Join-Path $build 'paged.dll'

if (-not (Test-Path $cli)) {
    throw 'build first (scripts/build.ps1)'
}

$source = Join-Path $dev 'fixtures\unit-gen'
$work = Join-Path $env:TEMP ('holotheca-switch-' + [guid]::NewGuid().ToString('N'))
$logs = Join-Path $env:TEMP ('holotheca-switch-logs-' + [guid]::NewGuid().ToString('N'))
Copy-Item $source $work -Recurse -Force
New-Item -ItemType Directory -Path $logs | Out-Null

try {
    Write-Host ("stress-switch: {0} concurrent switches -> {1}" -f $Switches, $work)

    $processes = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt $Switches; $i++) {
        $generation = if (($i % 2) -eq 0) { 'gen-0001' } else { 'gen-0002' }
        $startInfo = New-Object System.Diagnostics.ProcessStartInfo
        $startInfo.FileName = $cli
        $startInfo.Arguments = 'switch "{0}" {1}' -f $work, $generation
        $startInfo.UseShellExecute = $false
        $startInfo.CreateNoWindow = $true
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        $processes.Add([System.Diagnostics.Process]::Start($startInfo))
    }

    $failed = 0
    foreach ($process in $processes) {
        $process.WaitForExit()
        if ($process.ExitCode -ne 0) {
            $failed++
            $stderr = $process.StandardError.ReadToEnd()
            Write-Host ("  switch failed: {0}" -f $stderr.Trim())
        }
        else {
            $null = $process.StandardOutput.ReadToEnd()
        }
    }

    $currentPath = Join-Path $work 'CURRENT'
    $current = (Get-Content $currentPath -Raw).Trim()
    $tmpPath = Join-Path $work 'CURRENT.tmp'

    $ok = $true
    if ($failed -ne 0) { Write-Host ("FAIL {0} switch(es) exited non-zero" -f $failed); $ok = $false }
    if ($current -notin @('gen-0001', 'gen-0002')) {
        Write-Host ("FAIL CURRENT is not a known generation: '{0}'" -f $current)
        $ok = $false
    }
    if (Test-Path $tmpPath) { Write-Host 'FAIL CURRENT.tmp left behind'; $ok = $false }

    $unitOut = (& $cli unit $work $paged 2>$null | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) {
        Write-Host 'FAIL unit does not open after the race'
        $ok = $false
    }
    else {
        $info = $unitOut | ConvertFrom-Json
        if ($info.generation -ne $current) {
            Write-Host ("FAIL reported generation '{0}' != CURRENT '{1}'" -f $info.generation, $current)
            $ok = $false
        }
    }

    if (-not $ok) {
        Write-Host 'stress-switch: FAILED'
        exit 1
    }
    Write-Host ("  {0} switches ok, CURRENT = {1}, no tmp left" -f $Switches, $current)
    Write-Host 'stress-switch: ok'
    exit 0
}
finally {
    Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item $logs -Recurse -Force -ErrorAction SilentlyContinue
}
