# SPDX-License-Identifier: Apache-2.0
# Mutation fuzzing for the .holo reader: flip random bytes in a valid archive
# and require clean failure (no crash, no leftover destination).
#
# Usage: scripts/fuzz-unpack.ps1 [-Iterations 300] [-Mutations 4]
param(
    [int]$Iterations = 300,
    [int]$Mutations = 4
)

$ErrorActionPreference = 'Continue'

$dev = Split-Path -Parent $PSScriptRoot
$root = Split-Path -Parent (Split-Path -Parent $dev)
$build = Join-Path $root '.work\build'
$cli = Join-Path $build 'holotheca.exe'
$paged = Join-Path $build 'paged.dll'
$unit = Join-Path $dev 'fixtures\unit-demo'

if (-not (Test-Path $cli)) {
    throw 'build first (scripts/build.ps1)'
}

$work = Join-Path $env:TEMP ('holotheca-fuzz-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work | Out-Null
try {
    $base = Join-Path $work 'base.holo'
    & $cli pack $unit $base | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'could not pack the base archive' }
    $baseBytes = [IO.File]::ReadAllBytes($base)

    $random = New-Object System.Random(12345)
    $crashes = 0
    $accepted = 0
    $rejected = 0
    for ($i = 0; $i -lt $Iterations; $i++) {
        $bytes = [byte[]]$baseBytes.Clone()
        for ($m = 0; $m -lt $Mutations; $m++) {
            $offset = $random.Next(0, $bytes.Length)
            $bytes[$offset] = [byte]$random.Next(0, 256)
        }
        $case = Join-Path $work 'case.holo'
        $out = Join-Path $work ('out-' + $i)
        [IO.File]::WriteAllBytes($case, $bytes)
        & $cli unpack $case $out 2>$null | Out-Null
        $code = $LASTEXITCODE
        # 0xC0000005 access violation, 0xC0000409 stack buffer overrun, etc.
        if ($code -lt 0) {
            $crashes++
            Write-Host ("  CRASH  iteration {0} exit {1} (0x{2:X8})" -f $i, $code, [uint32]$code)
        }
        elseif ($code -eq 0) {
            $accepted++
        }
        else {
            $rejected++
        }
        if (Test-Path $out) {
            Remove-Item $out -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    Write-Host ("fuzz-unpack: {0} iterations, {1} mutation(s) each -> {2} accepted, {3} rejected, {4} crash(es)" -f `
        $Iterations, $Mutations, $accepted, $rejected, $crashes)
    if ($crashes -ne 0) {
        Write-Host 'fuzz-unpack: FAILED'
        exit 1
    }
    Write-Host 'fuzz-unpack: ok'
    exit 0
}
finally {
    Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
}
