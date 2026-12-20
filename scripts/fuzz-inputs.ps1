# SPDX-License-Identifier: Apache-2.0
# Mutation fuzzing for the JSON readers (manifest + lock): the validator must
# reject garbage cleanly, never crash.
#
# Usage: scripts/fuzz-inputs.ps1 [-Iterations 600]
param([int]$Iterations = 600)

$ErrorActionPreference = 'Continue'

$dev = Split-Path -Parent $PSScriptRoot
$root = Split-Path -Parent (Split-Path -Parent $dev)
$build = Join-Path $root '.work\build'
$cli = Join-Path $build 'holotheca.exe'
$unitManifest = Join-Path $dev 'fixtures\unit-demo\manifest.json'
$lockFile = Join-Path $build 'plugins.lock'

if (-not (Test-Path $cli)) {
    throw 'build first (scripts/build.ps1)'
}

$work = Join-Path $env:TEMP ('holotheca-fuzz-json-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work | Out-Null
try {
    $random = New-Object System.Random(4242)
    $manifestBytes = [IO.File]::ReadAllBytes($unitManifest)
    $lockBytes = [IO.File]::ReadAllBytes($lockFile)
    $cases = @(
        @{ name = 'unit manifest'; bytes = $manifestBytes; args = @('validate', 'unit') },
        @{ name = 'plugins.lock'; bytes = $lockBytes; args = @('lock') }
    )

    $crashes = 0
    foreach ($case in $cases) {
        $source = $case.bytes
        $accepted = 0
        $rejected = 0
        for ($i = 0; $i -lt $Iterations; $i++) {
            $bytes = [byte[]]$source.Clone()
            $mutations = $random.Next(1, 6)
            for ($m = 0; $m -lt $mutations; $m++) {
                $offset = $random.Next(0, $bytes.Length)
                $bytes[$offset] = [byte]$random.Next(0, 256)
            }
            $casePath = Join-Path $work 'case.json'
            [IO.File]::WriteAllBytes($casePath, $bytes)
            & $cli @($case.args) $casePath 2>$null | Out-Null
            $code = $LASTEXITCODE
            if ($code -lt 0) {
                $crashes++
                Write-Host ("  CRASH  {0} iteration {1} exit {2} (0x{3:X8})" -f `
                    $case.name, $i, $code, [uint32]$code)
            }
            elseif ($code -eq 0) { $accepted++ } else { $rejected++ }
        }
        Write-Host ("  {0}: {1} accepted, {2} rejected" -f $case.name, $accepted, $rejected)
    }

    Write-Host ("fuzz-inputs: {0} iterations per target, {1} crash(es)" -f $Iterations, $crashes)
    if ($crashes -ne 0) {
        Write-Host 'fuzz-inputs: FAILED'
        exit 1
    }
    Write-Host 'fuzz-inputs: ok'
    exit 0
}
finally {
    Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
}
