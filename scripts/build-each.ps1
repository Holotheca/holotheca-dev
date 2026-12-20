# SPDX-License-Identifier: Apache-2.0
# Build every repo that has a build.zig, then run its own `zig build test`
# when it declares one. This proves ADR-0002 clause 7 ("each repo can run its
# own end to end") and, since M3, also proves that a repo which claims tests
# really executes them: build-only and tested repos are reported separately so
# "it compiled" can never be mistaken for "it was tested".
#
# Output vocabulary (one summary line per bucket):
#   TESTED      built and ran `zig build test` successfully
#   BUILD-ONLY  built, but the repo declares no `test` step
#   SKIPPED     no build.zig, so nothing to build here
#   FAILED      a build or a test failed
$ErrorActionPreference = 'Continue'

$dev = Split-Path -Parent $PSScriptRoot
$repos = Split-Path -Parent $dev
$failed = 0

$tested = New-Object System.Collections.Generic.List[string]
$buildOnly = New-Object System.Collections.Generic.List[string]
$skipped = New-Object System.Collections.Generic.List[string]
$failedRepos = New-Object System.Collections.Generic.List[string]

$targets = Get-ChildItem $repos -Directory |
    Where-Object { Test-Path (Join-Path $_.FullName 'build.zig') } |
    Sort-Object Name

foreach ($t in $targets) {
    Write-Host ("== {0} ==" -f $t.Name)
    Push-Location $t.FullName
    try {
        & zig build 2>&1 | Out-Host
        if ($LASTEXITCODE -ne 0) {
            Write-Host ("BUILD FAILED  {0}" -f $t.Name)
            $failedRepos.Add($t.Name)
            $failed++
            continue
        }
        # Only run tests when the repo declares a `test` step; a repo without
        # one is reported as build-only, never as passing tests.
        $stepList = (& zig build -l 2>&1 | Out-String)
        $hasTest = ($stepList -split "`n" | Where-Object { $_ -match '^\s{2}test\b' }).Count -gt 0
        if ($hasTest) {
            & zig build test *>&1 | Write-Output
            if ($LASTEXITCODE -ne 0) {
                Write-Host ("TEST FAILED   {0}" -f $t.Name)
                $failedRepos.Add($t.Name)
                $failed++
            }
            else {
                $tested.Add($t.Name)
            }
        }
        else {
            Write-Host ("built; no test step  {0}" -f $t.Name)
            $buildOnly.Add($t.Name)
        }
    }
    finally {
        Pop-Location
    }
}

$missing = Get-ChildItem $repos -Directory |
    Where-Object { -not (Test-Path (Join-Path $_.FullName 'build.zig')) } |
    Sort-Object Name
foreach ($m in $missing) { $skipped.Add($m.Name) }

Write-Host ''
Write-Host ("TESTED      {0}: {1}" -f $tested.Count, ($tested -join ', '))
Write-Host ("BUILD-ONLY  {0}: {1}" -f $buildOnly.Count, ($buildOnly -join ', '))
Write-Host ("SKIPPED     {0} (no build.zig): {1}" -f $skipped.Count, ($skipped -join ', '))
Write-Host ("FAILED      {0}: {1}" -f $failedRepos.Count, ($failedRepos -join ', '))

if ($failed -ne 0) {
    Write-Host ("build-each: {0} failure(s)" -f $failed)
    exit 1
}
Write-Host ("build-each: ok ({0} repo(s) built, {1} with tests)" -f $targets.Count, $tested.Count)
exit 0
