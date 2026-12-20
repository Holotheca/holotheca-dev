# SPDX-License-Identifier: Apache-2.0
# R2: write a candidate manifest (JSON) for the deliverables of this workspace.
#
# Three kinds, three rule sets (plan section 6):
#   development-snapshot  what this machine built right now; tags are not in
#                         scope; a blank dev commit is allowed with a note
#   release-candidate     pins, clean trees, toolchain and artifact digests must
#                         verify; formal tags are NOT required
#   formal-release        additionally requires every target tag, cold start and
#                         signing to verify
#
# The writer is honest by construction: a fact it could not establish is
# recorded as status 'unverified' with a reason, never omitted. It never creates
# a tag, never pushes, never signs and never publishes anything.
#
# The holotheca-dev commit is recorded from an external vantage point: the
# default output lives in <workspace>\.work\release\, outside every checkout, so
# writing the manifest cannot change the tree it describes. If -Out points
# inside repos/holotheca-dev the dev commit is marked unverified and the manifest
# says why.
#
# ASCII only: Windows PowerShell 5.1 decodes a BOM-less .ps1 as ANSI.
#
# Usage:
#   scripts/write-candidate.ps1
#   scripts/write-candidate.ps1 -Kind release-candidate -Tag v0.1.0
#   scripts/write-candidate.ps1 -Kind formal-release -Tag v0.1.0 `
#       -ColdEvidence .work/logs/cold.log -SignatureEvidence .work/logs/sign.log
#
# Exit codes: 0 manifest written, 1 manifest written and -Strict saw a blocker,
#             3 usage or path error (nothing written).
[CmdletBinding()]
param(
    [ValidateSet('development-snapshot', 'release-candidate', 'formal-release')]
    [string]$Kind = 'development-snapshot',
    [string]$Out = '',
    [string]$Workspace = '',
    [string]$PinFile = '',
    [string]$Build = '',
    [string[]]$Tag = @(),
    [string]$DevCommit = '',
    [string]$ZigPath = '',
    [string[]]$BuildParameter = @(),
    [int]$ExpectPins = 12,
    [string]$ColdEvidence = '',
    [string]$SignatureEvidence = '',
    [switch]$Strict
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'release-common.ps1')

function New-Check {
    param([string]$Id, [string]$Status, [string]$Requirement, [string]$Detail)
    return [ordered]@{
        id          = $Id
        status      = $Status
        requirement = $Requirement
        detail      = $Detail
    }
}

function New-PinCompactList {
    param($PinRecords)
    $list = @()
    foreach ($record in $PinRecords) {
        $list += ('{0}@{1}' -f $record.repo, $record.pin_commit)
    }
    return $list
}

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------
$workspace = Resolve-HolothecaWorkspace -Workspace $Workspace
if (-not (Test-Path -LiteralPath $workspace)) {
    Write-Host ("write-candidate: workspace not found: {0}" -f $workspace)
    exit 3
}
$reposRoot = Join-Path $workspace 'repos'
$devRepo = Join-Path $reposRoot 'holotheca-dev'

if ([string]::IsNullOrWhiteSpace($PinFile)) {
    $PinFile = Join-Path $devRepo 'repos.yaml'
}
if (-not (Test-Path -LiteralPath $PinFile)) {
    Write-Host ("write-candidate: pin file not found: {0}" -f $PinFile)
    exit 3
}
if ([string]::IsNullOrWhiteSpace($Build)) {
    $buildDir = Join-Path $workspace '.work\build'
}
elseif ([System.IO.Path]::IsPathRooted($Build)) {
    $buildDir = $Build
}
else {
    $buildDir = Join-Path $workspace $Build
}

$stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss')
if ([string]::IsNullOrWhiteSpace($Out)) {
    $Out = Join-Path $workspace ('.work\release\{0}-{1}.json' -f $Kind, $stamp)
}
elseif (-not [System.IO.Path]::IsPathRooted($Out)) {
    $Out = Join-Path $workspace $Out
}
$Out = [System.IO.Path]::GetFullPath($Out)

$requirements = Get-HolothecaKindRequirements -Kind $Kind
if ($null -eq $requirements) {
    Write-Host ("write-candidate: unknown kind '{0}'" -f $Kind)
    exit 3
}

# ---------------------------------------------------------------------------
# Pins and checkouts
# ---------------------------------------------------------------------------
$pins = Read-HolothecaPins -PinFile $PinFile
$meta = Read-HolothecaPinMeta -PinFile $PinFile
if ($pins.Count -eq 0) {
    Write-Host ("write-candidate: {0} declares no pins" -f $PinFile)
    exit 3
}

$pinRecords = @()
$driftNames = @()
$missingNames = @()
$dirtyNames = @()
foreach ($name in $pins.Keys) {
    $entry = $pins[$name]
    $repoPath = Join-Path $reposRoot $name
    $state = Get-HolothecaRepoState -Path $repoPath

    $pinKind = 'commit'
    $pinValue = $entry.commit
    $expected = $entry.commit
    if ([string]::IsNullOrWhiteSpace($pinValue) -and -not [string]::IsNullOrWhiteSpace($entry.tag)) {
        $pinKind = 'tag'
        $pinValue = $entry.tag
        $expected = ''
        if ($state.is_repo) {
            $expected = (Resolve-HolothecaTag -RepoPath $repoPath -Tag $entry.tag).commit
        }
    }

    $status = 'unverified'
    $detail = ''
    if (-not $state.exists) {
        $status = 'missing'
        $detail = 'checkout missing'
        $missingNames += $name
    }
    elseif (-not $state.is_repo) {
        $status = 'missing'
        $detail = 'not a git checkout'
        $missingNames += $name
    }
    elseif ([string]::IsNullOrWhiteSpace($expected)) {
        $status = 'unverified'
        $detail = 'pin does not resolve to a commit (tag pin without a local tag?)'
    }
    elseif ($state.head -eq $expected) {
        $status = 'match'
        $detail = 'HEAD equals the pin'
    }
    else {
        $status = 'drift'
        $detail = ('HEAD {0} != pin {1}' -f (Get-HolothecaShort $state.head), (Get-HolothecaShort $expected))
        $driftNames += $name
    }
    if ($state.tree_clean -eq $false -and $state.is_repo) { $dirtyNames += $name }

    $pinRecords += [ordered]@{
        repo            = $name
        path            = (Get-HolothecaRelativePath -Base $workspace -Path $repoPath)
        kind            = $entry.kind
        pin_kind        = $pinKind
        pin_value       = $pinValue
        pin_commit      = $expected
        head            = $state.head
        pin_match       = $status
        tree_clean      = $state.tree_clean
        dirty_paths     = $state.dirty_paths
        detail          = $detail
    }
}

$pinsCompact = New-PinCompactList -PinRecords $pinRecords
$pinsDigest = Get-HolothecaStringSha256 -Text ($pinsCompact -join "`n")

# ---------------------------------------------------------------------------
# Toolchain
# ---------------------------------------------------------------------------
$toolchain = Get-HolothecaToolchain -ExpectedZig $meta.zig -ZigPath $ZigPath
$toolchainCompact = [ordered]@{
    zig        = $toolchain.zig.version
    powershell = ('{0} {1}' -f $toolchain.powershell.edition, $toolchain.powershell.version)
    os         = ($toolchain.os.caption + ' ' + $toolchain.os.version).Trim()
}

$buildParameters = Get-HolothecaBuildParameters -ZigVersion $toolchain.zig.version -Abi $meta.abi -Extra $BuildParameter

# ---------------------------------------------------------------------------
# dev commit (self-reference aware)
# ---------------------------------------------------------------------------
# NOTE: PowerShell variable names are case-insensitive, so a local variable
# must not reuse a parameter name: parameters are typed, and assigning a
# hashtable to a [string] parameter silently stringifies it. Hence $devState
# rather than $devCommit (the parameter is $DevCommit).
$devState = Get-HolothecaDevCommit -Workspace $workspace -Kind $Kind -DevCommitOverride $DevCommit -ManifestPath $Out

# ---------------------------------------------------------------------------
# Deliverables: every file under the build directory, digested as found.
# ---------------------------------------------------------------------------
$deliverables = @()
$buildMissing = $false
if (-not (Test-Path -LiteralPath $buildDir)) {
    $buildMissing = $true
}
else {
    $buildDirFull = (Resolve-Path -LiteralPath $buildDir).Path
    $files = @(Get-ChildItem -LiteralPath $buildDirFull -Recurse -File | Sort-Object FullName)
    $producerPins = @{}
    foreach ($record in $pinRecords) { $producerPins[$record.repo] = $record }
    foreach ($file in $files) {
        $relative = Get-HolothecaRelativePath -Base $buildDirFull -Path $file.FullName
        $name = $file.Name
        $producer = Get-HolothecaProducer -RelativePath $relative
        $producerCommit = ''
        $producerStatus = 'unknown'
        if ($producerPins.ContainsKey($producer)) {
            $producerCommit = $producerPins[$producer].pin_commit
            $producerStatus = $producerPins[$producer].pin_match
        }
        elseif ($producer -eq 'holotheca-dev') {
            $producerCommit = $devState.value
            $producerStatus = $devState.status
        }
        elseif ($producer -eq 'unknown') {
            $producerStatus = 'unknown'
        }

        $sidecar = [ordered]@{
            exists = $false
            path   = ''
            status = 'unverified'
            detail = 'no signature sidecar next to this file'
        }
        $sidecarPath = $file.FullName + '.sig'
        if (-not $name.EndsWith('.sig') -and (Test-Path -LiteralPath $sidecarPath)) {
            $sidecar.exists = $true
            $sidecar.path = Get-HolothecaRelativePath -Base $workspace -Path $sidecarPath
            $sidecar.status = 'unverified'
            $sidecar.detail = 'sidecar present; this writer does not verify signatures'
        }

        $sha = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLower()
        $deliverables += [ordered]@{
            name                 = $name
            build_path           = $relative
            path                 = (Get-HolothecaRelativePath -Base $workspace -Path $file.FullName)
            role                 = (Get-HolothecaFileRole -Name $name)
            producer             = $producer
            producer_commit      = $producerCommit
            producer_commit_status = $producerStatus
            bytes                = $file.Length
            modified_utc         = $file.LastWriteTimeUtc.ToString('yyyy-MM-ddTHH:mm:ssZ')
            sha256               = $sha
            digest_status        = 'verified'
            digest_detail        = 'sha256 computed from the file at write time; check-release.ps1 re-hashes it'
            sidecar_signature    = $sidecar
            dev_commit           = [ordered]@{
                value  = $devState.value
                status = $devState.status
                detail = $devState.detail
            }
            toolchain            = [ordered]@{
                zig        = $toolchain.zig.version
                powershell = $toolchainCompact.powershell
                os         = $toolchainCompact.os
                status     = 'recorded'
            }
            pins                 = $pinsCompact
            pins_sha256          = $pinsDigest
            build_parameters     = $buildParameters
        }
    }
}

# ---------------------------------------------------------------------------
# Tag scope. The writer resolves tags locally only; remote probing (which can
# touch the network) belongs to check-release.ps1.
# ---------------------------------------------------------------------------
$tagTargets = @()
$tagNames = @()
foreach ($t in @($Tag)) {
    if (-not [string]::IsNullOrWhiteSpace($t)) { $tagNames += $t.Trim() }
}
foreach ($name in $pins.Keys) {
    $declared = $pins[$name].tag
    if (-not [string]::IsNullOrWhiteSpace($declared) -and -not ($tagNames -contains $declared)) {
        $tagNames += $declared.Trim()
    }
}
$tagResults = @()
if ($tagNames.Count -gt 0) {
    foreach ($name in $pins.Keys) {
        $record = $null
        foreach ($r in $pinRecords) { if ($r.repo -eq $name) { $record = $r } }
        if ($null -eq $record -or [string]::IsNullOrWhiteSpace($record.pin_commit)) { continue }
        $repoPath = Join-Path $reposRoot $name
        foreach ($tagName in $tagNames) {
            $verdict = Test-HolothecaTagPoint -RepoPath $repoPath -Tag $tagName -ExpectedCommit $record.pin_commit -NoRemote
            $tagTargets += [ordered]@{
                repo            = $name
                tag             = $tagName
                expected_commit = $record.pin_commit
            }
            $tagResults += $verdict
        }
    }
}

# ---------------------------------------------------------------------------
# Cold start and signing: recorded only from supplied evidence, never assumed.
# ---------------------------------------------------------------------------
$coldResult = Test-HolothecaEvidenceLog -Path $ColdEvidence -ExpectedLastLine @('check-cold: ok')
$signResult = Test-HolothecaEvidenceLog -Path $SignatureEvidence -ExpectedLastLine @('sign-release: verified')

# ---------------------------------------------------------------------------
# Checks
# ---------------------------------------------------------------------------
$checks = @()

$pinMatchCount = 0
foreach ($record in $pinRecords) { if ($record.pin_match -eq 'match') { $pinMatchCount++ } }
$pinStatus = 'verified'
$pinDetail = ('{0}/{1} checkouts at the pinned commit' -f $pinMatchCount, $pinRecords.Count)
if ($driftNames.Count -gt 0 -or $missingNames.Count -gt 0) {
    $pinStatus = 'failed'
    $parts = @()
    if ($driftNames.Count -gt 0) { $parts += ('drift: ' + ($driftNames -join ', ')) }
    if ($missingNames.Count -gt 0) { $parts += ('missing: ' + ($missingNames -join ', ')) }
    $pinDetail = $pinDetail + '; ' + ($parts -join '; ')
}
$checks += New-Check -Id 'pins' -Status $pinStatus -Requirement $requirements.pins -Detail $pinDetail

$cleanStatus = 'verified'
$cleanDetail = 'every pinned checkout is clean'
if ($dirtyNames.Count -gt 0) {
    $cleanStatus = 'failed'
    $cleanDetail = ('{0} checkout(s) have uncommitted changes: {1}' -f $dirtyNames.Count, ($dirtyNames -join ', '))
}
$checks += New-Check -Id 'pins_clean' -Status $cleanStatus -Requirement $requirements.pins_clean -Detail $cleanDetail

if ($ExpectPins -le 0) {
    $checks += New-Check -Id 'pin_count' -Status 'not-required' -Requirement 'not-required' -Detail ('pin count not compared (-ExpectPins {0})' -f $ExpectPins)
}
elseif ($pinRecords.Count -eq $ExpectPins) {
    $checks += New-Check -Id 'pin_count' -Status 'verified' -Requirement $requirements.pin_count -Detail ('{0} pins, expected {1}' -f $pinRecords.Count, $ExpectPins)
}
else {
    $checks += New-Check -Id 'pin_count' -Status 'failed' -Requirement $requirements.pin_count -Detail ('{0} pins, expected {1}' -f $pinRecords.Count, $ExpectPins)
}

$checks += New-Check -Id 'dev_commit' -Status $devState.status -Requirement $requirements.dev_commit -Detail $devState.detail

if ($buildMissing) {
    $artStatus = 'unverified'
    $artDetail = ('build directory not found: {0} (run scripts/build.ps1)' -f $buildDir)
}
else {
    $artStatus = 'verified'
    $artDetail = ('{0} deliverable(s) digested under {1}' -f $deliverables.Count, (Get-HolothecaRelativePath -Base $workspace -Path $buildDir))
}
$checks += New-Check -Id 'artifacts' -Status $artStatus -Requirement $requirements.artifacts -Detail $artDetail

$tcStatus = 'verified'
$tcProblems = @()
if ($toolchain.zig.status -eq 'mismatch') { $tcStatus = 'failed'; $tcProblems += $toolchain.zig.detail }
elseif ($toolchain.zig.status -ne 'verified') { $tcStatus = 'unverified'; $tcProblems += $toolchain.zig.detail }
if ($toolchain.git.status -ne 'verified') { $tcProblems += $toolchain.git.detail }
if ($toolchain.os.status -ne 'verified' -and $tcStatus -eq 'verified') { $tcStatus = 'unverified' }
$tcDetail = ('zig {0}; PowerShell {1} {2}; {3}' -f $toolchain.zig.version, $toolchain.powershell.edition, $toolchain.powershell.version, $toolchain.os.caption)
if ($tcProblems.Count -gt 0) { $tcDetail = $tcDetail + '; ' + ($tcProblems -join '; ') }
$checks += New-Check -Id 'toolchain' -Status $tcStatus -Requirement $requirements.toolchain -Detail $tcDetail

if ($tagNames.Count -eq 0) {
    $tagStatus = 'not-required'
    $tagDetail = 'no tag targets declared; a candidate may verify pins only'
    if ($requirements.tags -eq 'required') {
        $tagStatus = 'unverified'
        $tagDetail = 'formal release requires tag targets: pass -Tag <label>'
    }
}
else {
    $okCount = 0
    $tagProblems = @()
    foreach ($result in $tagResults) {
        if ($result.status -eq 'ok') { $okCount++ }
        else { $tagProblems += ('{0} {1}' -f $result.tag, $result.status) }
    }
    if ($tagProblems.Count -eq 0) {
        $tagStatus = 'verified'
        $tagDetail = ('{0}/{1} tag target(s) resolve to the pinned commit (local resolution only)' -f $okCount, $tagResults.Count)
    }
    else {
        $tagStatus = 'failed'
        $tagDetail = ('{0}/{1} tag target(s) resolve; problems: {2} (local resolution only)' -f $okCount, $tagResults.Count, ($tagProblems -join ', '))
    }
}
$checks += New-Check -Id 'tags' -Status $tagStatus -Requirement $requirements.tags -Detail $tagDetail

$checks += New-Check -Id 'cold_start' -Status $coldResult.status -Requirement $requirements.cold_start -Detail ('{0} (evidence: {1})' -f $coldResult.detail, $(if ($coldResult.path) { $coldResult.path } else { 'none' }))

if ($signResult.status -eq 'verified') {
    $signStatus = 'verified'
    $signDetail = $signResult.detail
}
elseif (-not [string]::IsNullOrWhiteSpace($env:HOLOTHECA_PUBLIC_KEY)) {
    $signStatus = 'unverified'
    $signDetail = 'HOLOTHECA_PUBLIC_KEY is set but this writer does not run the verifier; check-release.ps1 -Verify does'
}
else {
    $signStatus = 'unverified'
    $signDetail = 'no -SignatureEvidence log and no HOLOTHECA_PUBLIC_KEY: signing was not checked'
}
$checks += New-Check -Id 'signing' -Status $signStatus -Requirement $requirements.signing -Detail $signDetail

$checks += New-Check -Id 'self_digest' -Status 'not-applicable' -Requirement 'not-required' -Detail 'a file cannot record its own digest; publish the sha256 printed by this run alongside it'

# ---------------------------------------------------------------------------
# Aggregate
# ---------------------------------------------------------------------------
$blockers = @()
$unverified = @()
$verifiedCount = 0
foreach ($check in $checks) {
    if ($check.status -eq 'verified') { $verifiedCount++ }
    if ($check.status -eq 'unverified') {
        $unverified += [ordered]@{ check = $check.id; requirement = $check.requirement; reason = $check.detail }
    }
    if ($check.requirement -eq 'required' -and $check.status -ne 'verified') {
        $blockers += ('{0}: {1}' -f $check.id, $check.detail)
    }
}
$required = @()
foreach ($key in $requirements.Keys) {
    if ($requirements[$key] -eq 'required') { $required += $key }
}
$requiredVerified = 0
foreach ($check in $checks) {
    if ($check.requirement -eq 'required' -and $check.status -eq 'verified') { $requiredVerified++ }
}

if ($blockers.Count -gt 0) { $verdict = 'not-ready' }
elseif ($unverified.Count -gt 0) { $verdict = 'ready-with-unverified' }
else { $verdict = 'complete' }

$manifest = [ordered]@{
    schema          = $script:HolothecaManifestSchema
    manifest_kind   = $Kind
    kind_note       = (Get-HolothecaKindNote -Kind $Kind)
    generated_utc   = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    generator       = [ordered]@{
        script             = 'repos/holotheca-dev/scripts/write-candidate.ps1'
        powershell_version = $toolchain.powershell.version
        powershell_edition = $toolchain.powershell.edition
        shell_path         = $toolchain.powershell.shell
    }
    schema_note     = ('Each deliverable lists the 12-pin set as "repo@commit" strings and binds the detailed pin records at the top level through pins_sha256. ' +
        'Every check carries a status: verified, failed, unverified, not-required or not-applicable. Unverified facts are listed in "unverified" and are never omitted.')
    workspace       = [ordered]@{
        root     = $workspace
        repos    = $reposRoot
        pin_file = $PinFile
        build_dir = $buildDir
        manifest_path = $Out
        pin_meta = $meta
    }
    requirements    = $requirements
    dev_commit      = $devState
    toolchain       = $toolchain
    pins            = $pinRecords
    pin_set         = [ordered]@{
        count             = $pinRecords.Count
        expected_count    = $ExpectPins
        sha256_of_pin_set = $pinsDigest
    }
    build_parameters = $buildParameters
    deliverables    = $deliverables
    tag_scope       = $tagTargets
    tag_results_local_only = $tagResults
    checks          = $checks
    unverified      = $unverified
    blockers        = $blockers
    readiness       = [ordered]@{
        verdict           = $verdict
        required_checks   = $required
        required_verified = $requiredVerified
        required_total    = $required.Count
        unverified_count  = $unverified.Count
        blocker_count     = $blockers.Count
    }
    evidence        = [ordered]@{
        cold_start = $coldResult
        signing    = $signResult
    }
    self_digest     = [ordered]@{
        status = 'not-applicable'
        detail = 'the manifest cannot contain its own digest; the writer prints it and check-release.ps1 reads the file it was given'
    }
}

# Freeze the candidate identity before writing: evidence logs quote this digest,
# so a log from another candidate (or from before an artifact changed) cannot be
# presented as proof for this one. The digest is computed over a JSON round-trip
# so the gate, which parses the file, sees exactly the same shapes.
$json = $manifest | ConvertTo-Json -Depth 12
$manifest['candidate_digest'] = Get-HolothecaCandidateDigest -Manifest ($json | ConvertFrom-Json)
$json = $manifest | ConvertTo-Json -Depth 12
Write-HolothecaTextFile -Path $Out -Text ($json + "`n")
$manifestBytes = (Get-Item -LiteralPath $Out).Length
$manifestHash = (Get-FileHash -LiteralPath $Out -Algorithm SHA256).Hash.ToLower()

# ---------------------------------------------------------------------------
# Report
# ---------------------------------------------------------------------------
Write-Host ''
Write-Host ('write-candidate: kind {0}' -f $Kind)
Write-Host ('  workspace   {0}' -f $workspace)
Write-Host ('  pins        {0} ({1} match, {2} drift, {3} missing)' -f $pinRecords.Count, $pinMatchCount, $driftNames.Count, $missingNames.Count)
Write-Host ('  deliverables {0} ({1})' -f $deliverables.Count, (Get-HolothecaRelativePath -Base $workspace -Path $buildDir))
Write-Host ('  dev commit  {0} ({1})' -f (Get-HolothecaShort $devState.value), $devState.status)
Write-Host ('  toolchain   zig {0}, PowerShell {1} {2}' -f $toolchain.zig.version, $toolchain.powershell.edition, $toolchain.powershell.version)
Write-Host ''
Write-Host '  checks:'
foreach ($check in $checks) {
    Write-Host ('    {0,-13} {1,-11} {2}' -f $check.status.ToUpper(), $check.id, $check.detail)
}
Write-Host ''
Write-Host ('  required checks verified: {0}/{1}' -f $requiredVerified, $required.Count)
if ($unverified.Count -gt 0) {
    Write-Host ('  unverified ({0}): {1}' -f $unverified.Count, (($unverified | ForEach-Object { $_.check }) -join ', '))
}
else {
    Write-Host '  unverified: none'
}
if ($blockers.Count -gt 0) {
    Write-Host ('  blockers ({0}):' -f $blockers.Count)
    foreach ($blocker in $blockers) { Write-Host ('    - {0}' -f $blocker) }
}
else {
    Write-Host '  blockers: none'
}
Write-Host ''
Write-Host ('  wrote {0}' -f $Out)
Write-Host ('  bytes {0}, sha256 {1}' -f $manifestBytes, $manifestHash)
if ($verdict -eq 'complete') {
    Write-Host '  readiness: complete (every check verified in this run)'
}
elseif ($verdict -eq 'ready-with-unverified') {
    Write-Host ('  readiness: ready, but {0} check(s) are NOT verified: {1}' -f $unverified.Count, (($unverified | ForEach-Object { $_.check }) -join ', '))
    Write-Host '  this manifest does not claim a release'
}
else {
    Write-Host ('  readiness: NOT READY ({0} blocker(s))' -f $blockers.Count)
    Write-Host '  this manifest does not claim a release'
}

if ($Strict -and $blockers.Count -gt 0) {
    Write-Host 'write-candidate: NOT READY (-Strict)'
    exit 1
}
Write-Host 'write-candidate: wrote manifest'
exit 0
