# SPDX-License-Identifier: Apache-2.0
# Cold-start check: clone every repo at the commit pinned in repos.yaml into a
# temporary tree and run the full gate there. Proves the workspace is
# reproducible from pins alone, not from uncommitted files on this machine.
#
# Usage: scripts/check-cold.ps1 [-Keep] [-SkipGate]
#        [-RecordArtifacts <file.json>] [-CompareArtifacts <baseline.json>]
#
# R4 (decision 21) needs TWO clean builds compared on artifact digests. Run this
# twice: the first run records, the second compares. Only the canonical digests
# are compared, because the COFF timestamp and the RSDS PDB GUID change with the
# clock and the build directory (see docs/status/2026-12-13-commit-set.md 3.1);
# raw digests are recorded too and every build-identity-only difference is named.
# For external R4 evidence pass -Keep: check-release recomputes every recorded
# digest from the retained build directory instead of trusting the JSON alone.
param(
    [switch]$Keep,
    [switch]$SkipGate,
    [string]$RecordArtifacts = '',
    [string]$CompareArtifacts = '',
    [string]$CandidateDigest = '',
    [switch]$ForceRecord
)

$ErrorActionPreference = 'Continue'

$dev = Split-Path -Parent $PSScriptRoot
$repos = Split-Path -Parent $dev
$pinFile = Join-Path $dev 'repos.yaml'

if (-not (Test-Path $pinFile)) {
    Write-Host "check-cold: no repos.yaml at $pinFile"
    exit 1
}

$pins = @{}
$current = $null
foreach ($line in (Get-Content $pinFile -Encoding UTF8)) {
    if ($line -match '^  ([A-Za-z0-9_-]+):\s*$') {
        $current = $matches[1]
        continue
    }
    if ($line -match '^    commit:\s*([0-9a-f]{40})') {
        if ($null -ne $current) {
            $pins[$current] = $matches[1]
        }
    }
}

if ($pins.Count -eq 0) {
    Write-Host 'check-cold: no pinned commits found'
    exit 1
}

$runId = [guid]::NewGuid().ToString('N')
if (-not [string]::IsNullOrWhiteSpace($RecordArtifacts)) {
    if ([System.IO.Path]::IsPathRooted($RecordArtifacts)) {
        $RecordArtifacts = [System.IO.Path]::GetFullPath($RecordArtifacts)
    }
    else {
        $RecordArtifacts = [System.IO.Path]::GetFullPath((Join-Path (Get-Location).Path $RecordArtifacts))
    }
    if ((Test-Path -LiteralPath $RecordArtifacts) -and -not $ForceRecord) {
        Write-Host ("check-cold: refusing to overwrite an existing artifact baseline: {0}" -f $RecordArtifacts)
        Write-Host 'check-cold: record a second run to a different path; the baseline is the first run'
        exit 1
    }
}
if (-not [string]::IsNullOrWhiteSpace($CompareArtifacts)) {
    if ([System.IO.Path]::IsPathRooted($CompareArtifacts)) {
        $CompareArtifacts = [System.IO.Path]::GetFullPath($CompareArtifacts)
    }
    else {
        $CompareArtifacts = [System.IO.Path]::GetFullPath((Join-Path (Get-Location).Path $CompareArtifacts))
    }
    if ([string]::IsNullOrWhiteSpace($RecordArtifacts)) {
        Write-Host 'check-cold: -CompareArtifacts also needs -RecordArtifacts for this run'
        exit 1
    }
    if ($RecordArtifacts -eq $CompareArtifacts) {
        Write-Host 'check-cold: the comparison baseline and this run must be different files'
        exit 1
    }
    if (-not (Test-Path -LiteralPath $CompareArtifacts)) {
        Write-Host ("check-cold: baseline not found: {0}" -f $CompareArtifacts)
        exit 1
    }
}

$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('holotheca-cold-' + [guid]::NewGuid().ToString('N'))
$tempRepos = Join-Path $tempRoot 'repos'
New-Item -ItemType Directory -Path $tempRepos | Out-Null

Write-Host ("check-cold: {0} pinned repo(s) -> {1}" -f $pins.Count, $tempRoot)

$cloneFailed = 0
foreach ($name in ($pins.Keys | Sort-Object)) {
    $src = Join-Path $repos $name
    $dst = Join-Path $tempRepos $name
    if (-not (Test-Path $src)) {
        Write-Host ("  missing source: {0}" -f $name)
        $cloneFailed++
        continue
    }
    & git clone --quiet --no-hardlinks $src $dst 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Host ("  clone failed: {0}" -f $name)
        $cloneFailed++
        continue
    }
    & git -C $dst checkout --quiet --detach $pins[$name] 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Host ("  checkout failed: {0} @ {1}" -f $name, $pins[$name])
        $cloneFailed++
        continue
    }
    $head = (& git -C $dst rev-parse HEAD).Trim()
    $state = if ($head -eq $pins[$name]) { 'ok' } else { 'MISMATCH' }
    if ($state -ne 'ok') { $cloneFailed++ }
    Write-Host ("  {0,-7} {1} {2}" -f $state, $name, $head.Substring(0, 12))
}

# The dev repo carries the scripts; clone it at its current committed HEAD.
$devDst = Join-Path $tempRepos 'holotheca-dev'
& git clone --quiet --no-hardlinks $dev $devDst 2>&1 | Out-Null
$devHead = (& git -C $dev rev-parse HEAD).Trim()
& git -C $devDst checkout --quiet --detach $devHead 2>&1 | Out-Null
Write-Host ("  ok      holotheca-dev {0}" -f $devHead.Substring(0, 12))

if ($cloneFailed -ne 0) {
    Write-Host ("check-cold: {0} clone/checkout failure(s)" -f $cloneFailed)
    if (-not $Keep) { Remove-Item $tempRoot -Recurse -Force -ErrorAction SilentlyContinue }
    exit 1
}

$gateExit = 0
if (-not $SkipGate) {
    $gate = Join-Path $devDst 'scripts\check-all.ps1'
    & $gate 2>&1 | Out-Host
    $gateExit = $LASTEXITCODE
}
else {
    $build = Join-Path $devDst 'scripts\demo.ps1'
    & $build 2>&1 | Out-Host
    $gateExit = $LASTEXITCODE
}

# --- artifact record / comparison (R4) -------------------------------------
Write-Host ("check-cold: run-id {0}" -f $runId)
Write-Host ("check-cold: gate {0}" -f $(if ($SkipGate) { 'skipped' } else { 'full' }))
if (-not [string]::IsNullOrWhiteSpace($CandidateDigest)) {
    Write-Host ("candidate_digest={0}" -f $CandidateDigest)
}
if ($SkipGate -and
    (-not [string]::IsNullOrWhiteSpace($RecordArtifacts) -or -not [string]::IsNullOrWhiteSpace($CompareArtifacts))) {
    Write-Host 'check-cold: -SkipGate cannot produce R4 artifact evidence; run the full gate'
    exit 1
}
$artifactHelper = Join-Path $dev 'scripts\release-common.ps1'
if (-not (Test-Path $artifactHelper)) { $artifactHelper = Join-Path $devDst 'scripts\release-common.ps1' }
if ((Test-Path $artifactHelper) -and
    (-not [string]::IsNullOrWhiteSpace($RecordArtifacts) -or -not [string]::IsNullOrWhiteSpace($CompareArtifacts))) {
    . $artifactHelper
    $buildDir = Join-Path $tempRoot '.work\build'
    # Facts the candidate comparator will check: the commits actually checked
    # out, the dev commit, the toolchain and the build parameters this run used.
    $actualPins = [ordered]@{}
    foreach ($name in ($pins.Keys | Sort-Object)) {
        $dst = Join-Path $tempRepos $name
        $head = (& git -C $dst rev-parse HEAD).Trim()
        $actualPins[$name] = $head
    }
    $zigVersion = (& zig version).Trim()
    $clonedPinFile = Join-Path $devDst 'repos.yaml'
    $abi = ''
    if (Test-Path -LiteralPath $clonedPinFile) {
        $abi = [string]((Read-HolothecaPinMeta -PinFile $clonedPinFile).abi)
    }
    $coldBuildParameters = Get-HolothecaBuildParameters -ZigVersion $zigVersion -Abi $abi
    $record = Get-HolothecaDeliveryRecord -BuildDir $buildDir
    $lockProblems = @()
    foreach ($key in (Get-HolothecaRecordKeys $record)) {
        $entry = Get-HolothecaRecordEntry $record $key
        if ($key -eq 'plugins.lock' -and [string]$entry.lock_status -ne 'verified') {
            $lockProblems += ('lock bindings are not verified ({0})' -f [string]$entry.lock_status)
        }
    }
    if (-not $record.Contains('plugins.lock')) {
        $lockProblems += 'the build produced no plugins.lock'
    }
    Write-Host ("check-cold: {0} artifact(s) in {1}" -f $record.Count, $buildDir)
    if ($lockProblems.Count -gt 0) {
        foreach ($problem in $lockProblems) { Write-Host ("  FAIL  plugins.lock: {0}" -f $problem) }
        $gateExit = 1
    }
    if ($record.Count -eq 0) {
        Write-Host 'check-cold: no artifacts were produced; this run cannot be R4 evidence'
        $gateExit = 1
    }
    $recordDoc = [ordered]@{
        run_id           = $runId
        candidate_digest = $CandidateDigest
        gate             = $(if ($SkipGate) { 'skipped' } else { 'full' })
        gate_exit        = $gateExit
        recorded_utc     = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        root             = $tempRoot
        pins             = $actualPins
        dev_commit       = $devHead
        toolchain        = [ordered]@{ zig = $zigVersion }
        build_parameters = $coldBuildParameters
        artifacts        = $record
    }
    if (-not [string]::IsNullOrWhiteSpace($CompareArtifacts)) {
        $baseline = (Get-Content -LiteralPath $CompareArtifacts -Raw -Encoding UTF8) | ConvertFrom-Json
        $baselineRun = [string]$baseline.run_id
        if ([string]::IsNullOrWhiteSpace($baselineRun)) {
            Write-Host '  FAIL  baseline has no run_id; it is not a R4 build record'
            $gateExit = 1
        }
        elseif ($baselineRun -eq $runId) {
            Write-Host '  FAIL  this run reuses the baseline run_id; two clean runs are required'
            $gateExit = 1
        }
        elseif (-not [string]::IsNullOrWhiteSpace($CandidateDigest) -and
                [string]$baseline.candidate_digest -ne $CandidateDigest) {
            Write-Host '  FAIL  the baseline was recorded for a different candidate'
            $gateExit = 1
        }
        $contextProblems = @()
        if ($null -eq $baseline.pins) {
            $contextProblems += 'the baseline record has no pins'
        }
        elseif ((ConvertTo-Json $baseline.pins -Compress -Depth 6) -ne
                (ConvertTo-Json $actualPins -Compress -Depth 6)) {
            $contextProblems += 'the two runs checked out different pins'
        }
        if ([string]$baseline.dev_commit -ne $devHead) {
            $contextProblems += 'the two runs used different dev commits'
        }
        if ([string]$baseline.toolchain.zig -ne $zigVersion) {
            $contextProblems += 'the two runs used different toolchains'
        }
        if ($null -eq $baseline.build_parameters) {
            $contextProblems += 'the baseline record has no build parameters'
        }
        elseif ((ConvertTo-Json $baseline.build_parameters -Compress -Depth 6) -ne
                (ConvertTo-Json $coldBuildParameters -Compress -Depth 6)) {
            $contextProblems += 'the two runs used different build parameters'
        }
        $scope = @((Get-HolothecaRecordKeys $baseline.artifacts) +
                   (Get-HolothecaRecordKeys $record) | Sort-Object -Unique)
        $comparison = Compare-HolothecaDeliveryRecord -CandidateRecord $baseline.artifacts `
            -BuildRecord $record -Scope $scope
        Write-Host ("check-cold: {0} compared, {1} build-identity-only, {2} different, {3} missing" -f
            $comparison.compared.Count, $comparison.identity_only.Count,
            $comparison.different.Count, $comparison.missing.Count)
        if ($comparison.identity_only.Count -gt 0) {
            Write-Host ("  note  build identity only (raw differs, named fields are the cause): {0}" -f ($comparison.identity_only -join ', '))
        }
        foreach ($item in $comparison.different) { Write-Host ("  FAIL  {0}" -f $item) }
        foreach ($item in $comparison.missing) { Write-Host ("  FAIL  {0}" -f $item) }
        foreach ($item in $contextProblems) { Write-Host ("  FAIL  {0}" -f $item) }
        if ($comparison.status -ne 'verified' -or $contextProblems.Count -gt 0) {
            $gateExit = 1
        }
        $recordDoc.gate_exit = $gateExit
        $recordDoc.comparison = [ordered]@{
            status           = $comparison.status
            compared         = @($comparison.compared)
            identity_only    = @($comparison.identity_only)
            different        = @($comparison.different)
            missing          = @($comparison.missing)
            extra            = @($comparison.extra)
            context_problems = @($contextProblems)
            detail           = $comparison.detail
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($RecordArtifacts)) {
        $json = ($recordDoc | ConvertTo-Json -Depth 10)
        [System.IO.File]::WriteAllText($RecordArtifacts, ($json + "`n"), (New-Object System.Text.UTF8Encoding($false)))
        Write-Host ("check-cold: recorded {0}" -f $RecordArtifacts)
    }
}

if ($Keep) {
    Write-Host ("check-cold: kept {0}" -f $tempRoot)
}
else {
    Remove-Item $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
}

if ($gateExit -ne 0) {
    Write-Host 'check-cold: FAILED'
    exit $gateExit
}
if ($SkipGate) {
    Write-Host 'check-cold: skipped-gate (not a full R4 run)'
    exit 0
}
Write-Host 'check-cold: ok'
exit 0
