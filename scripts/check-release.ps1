# SPDX-License-Identifier: Apache-2.0
# R3 release gate. Verifies the scope declared by a candidate manifest
# (scripts/write-candidate.ps1) or, with no -Manifest, the pins in repos.yaml.
#
# For every target tag it separates three outcomes that used to look alike:
#   local-missing  the tag is absent locally and the remote does not have it
#   not-fetched    the remote advertises the tag, the local clone does not have
#   mismatch       the tag resolves to a commit other than the pinned one
# 'ok' is the only passing outcome. A development snapshot or a release
# candidate does NOT require formal tags to exist; a formal release does, and
# returns a non-zero exit code for a missing or mismatched tag.
#
# Skipped cold start and skipped signing are reported as UNVERIFIED,
# individually, every time. The gate never prints a complete pass while a check
# in its scope was not verified.
#
# Read-only: it never creates, moves or deletes a tag, never pushes and never
# writes to a checkout.
#
# ASCII only: Windows PowerShell 5.1 decodes a BOM-less .ps1 as ANSI.
#
# Usage:
#   scripts/check-release.ps1
#   scripts/check-release.ps1 -Manifest .work/release/<file>.json
#   scripts/check-release.ps1 -Tag v0.1.0 -Kind formal-release
#   scripts/check-release.ps1 -Manifest <file> -SkipCold -NoRemote
#
# Exit codes:
#   0  PASS or PASS (PARTIAL): no required check failed
#   1  FAIL: a required check failed (drift, digest mismatch, missing or
#      mismatched tag)
#   2  INCOMPLETE: a required check could not be verified (including skipped
#      cold start or signing in a formal release)
#   3  usage, manifest or path error
[CmdletBinding()]
param(
    [string]$Manifest = '',
    [ValidateSet('', 'development-snapshot', 'release-candidate', 'formal-release')]
    [string]$Kind = '',
    [string[]]$Tag = @(),
    [string]$Workspace = '',
    [switch]$SkipCold,
    [string]$ColdEvidence = '',
    [string]$ColdEvidence2 = '',
    [string]$ColdRecord = '',
    [string]$ColdRecord2 = '',
    [string]$EvidenceDir = '',
    [switch]$SkipSignature,
    [string]$SignatureEvidence = '',
    [switch]$NoRemote
)

$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot 'release-common.ps1')

$script:checks = @()

function Add-Check {
    param([string]$Id, [string]$Status, [string]$Requirement, [string]$Detail)
    $script:checks += [ordered]@{
        id          = $Id
        status      = $Status
        requirement = $Requirement
        detail      = $Detail
    }
}

function Get-RequirementOrDefault {
    param($Table, [string]$Key, [string]$Default)
    if ($null -ne $Table -and $Table.Contains($Key)) { return [string]$Table[$Key] }
    return $Default
}

function Resolve-ScopePath {
    param([string]$Workspace, [string]$ReposRoot, [string]$Repo, [string]$Recorded = '')
    if (-not [string]::IsNullOrWhiteSpace($Recorded)) {
        $candidate = $Recorded -replace '/', '\'
        if ([System.IO.Path]::IsPathRooted($candidate)) { return [System.IO.Path]::GetFullPath($candidate) }
        return [System.IO.Path]::GetFullPath((Join-Path $Workspace $candidate))
    }
    return (Join-Path $ReposRoot $Repo)
}

# ---------------------------------------------------------------------------
# Resolve scope: manifest first, repos.yaml otherwise.
# ---------------------------------------------------------------------------
$workspace = Resolve-HolothecaWorkspace -Workspace $Workspace
$reposRoot = Join-Path $workspace 'repos'
$manifestData = $null
$manifestPath = ''
$source = 'repos.yaml'

if (-not [string]::IsNullOrWhiteSpace($Manifest)) {
    $manifestPath = $Manifest
    if (-not [System.IO.Path]::IsPathRooted($manifestPath)) { $manifestPath = Join-Path $workspace $manifestPath }
    $manifestPath = [System.IO.Path]::GetFullPath($manifestPath)
    if (-not (Test-Path -LiteralPath $manifestPath)) {
        Write-Host ('check-release: manifest not found: {0}' -f $manifestPath)
        exit 3
    }
    try {
        $manifestData = (Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8) | ConvertFrom-Json
    }
    catch {
        Write-Host ('check-release: manifest is not valid JSON: {0}' -f $_.Exception.Message)
        exit 3
    }
    if ($null -eq $manifestData -or -not $manifestData.PSObject.Properties.Match('schema').Count) {
        Write-Host 'check-release: manifest has no schema field'
        exit 3
    }
    if ([string]$manifestData.schema -ne $script:HolothecaManifestSchema) {
        Write-Host ('check-release: unsupported manifest schema "{0}" (expected {1})' -f $manifestData.schema, $script:HolothecaManifestSchema)
        exit 3
    }
    $source = ('manifest ' + (Get-HolothecaRelativePath -Base $workspace -Path $manifestPath))
}

$resolvedKind = $Kind
if ([string]::IsNullOrWhiteSpace($resolvedKind)) {
    if ($null -ne $manifestData -and -not [string]::IsNullOrWhiteSpace([string]$manifestData.manifest_kind)) {
        $resolvedKind = [string]$manifestData.manifest_kind
    }
    else {
        $resolvedKind = 'development-snapshot'
    }
}
if ($script:HolothecaKinds -notcontains $resolvedKind) {
    Write-Host ('check-release: unknown kind "{0}" (expected one of: {1})' -f $resolvedKind, ($script:HolothecaKinds -join ', '))
    exit 3
}
if (-not [string]::IsNullOrWhiteSpace($Kind) -and $null -ne $manifestData -and [string]$manifestData.manifest_kind -ne $Kind) {
    Write-Host ('check-release: -Kind {0} overrides the manifest kind {1}' -f $Kind, $manifestData.manifest_kind)
}

$requirements = Get-HolothecaKindRequirements -Kind $resolvedKind
# Evidence must be bound to this candidate. Without a manifest the identity is
# the pin set this run resolves from repos.yaml.
$candidateDigest = ''
if ($null -ne $manifestData) {
    try {
        $candidateDigest = Get-HolothecaCandidateDigest -Manifest $manifestData
        Write-Host ('  candidate  {0}' -f (Get-HolothecaShort $candidateDigest))
    }
    catch {
        Write-Host ('check-release: cannot derive the candidate identity: {0}' -f $_.Exception.Message)
        exit 3
    }
}
else {
    # Without a frozen candidate manifest there is nothing to bind evidence to,
    # so any supplied log stays unverified (decision: evidence must name the
    # candidate).
    Write-Host '  candidate  (none: no manifest, evidence cannot be bound)'
}
if ($null -ne $manifestData -and $null -ne $manifestData.PSObject.Properties.Match('requirements').Count -and $manifestData.requirements) {
    # Honour the manifest's own rule set, but never let it drop below the
    # built-in defaults for the kind: a manifest can tighten the gate, never
    # relax it. A hand-edited manifest must not be able to turn a formal
    # release into a pin-only check.
    $rank = @{ 'not-required' = 0; 'recorded' = 1; 'optional' = 2; 'required' = 3 }
    $defaults = $requirements
    $requirements = [ordered]@{}
    foreach ($key in $defaults.Keys) {
        $requirements[$key] = $defaults[$key]
    }
    foreach ($prop in $manifestData.requirements.PSObject.Properties) {
        if (-not $requirements.Contains($prop.Name)) { continue }
        $declared = [string]$prop.Value
        if (-not $rank.ContainsKey($declared)) { continue }
        $current = [string]$requirements[$prop.Name]
        if (-not $rank.ContainsKey($current)) { continue }
        if ($rank[$declared] -gt $rank[$current]) { $requirements[$prop.Name] = $declared }
    }
}

# Scope records: repo, expected commit, repo path.
$scope = @()
if ($null -ne $manifestData) {
    foreach ($pin in @($manifestData.pins)) {
        $repo = [string]$pin.repo
        if ([string]::IsNullOrWhiteSpace($repo)) { continue }
        $scope += [ordered]@{
            repo            = $repo
            expected_commit = [string]$pin.pin_commit
            path            = (Resolve-ScopePath -Workspace $workspace -ReposRoot $reposRoot -Repo $repo -Recorded ([string]$pin.path))
            recorded_match  = [string]$pin.pin_match
        }
    }
    if ($scope.Count -eq 0) {
        Write-Host 'check-release: manifest declares no pins, so there is nothing to verify'
        exit 3
    }
}
else {
    $pinFile = Join-Path (Join-Path $reposRoot 'holotheca-dev') 'repos.yaml'
    if (-not (Test-Path -LiteralPath $pinFile)) {
        Write-Host ('check-release: no pin file at {0}' -f $pinFile)
        exit 3
    }
    $pins = Read-HolothecaPins -PinFile $pinFile
    if ($pins.Count -eq 0) {
        Write-Host ('check-release: {0} declares no pins' -f $pinFile)
        exit 3
    }
    foreach ($name in $pins.Keys) {
        $entry = $pins[$name]
        $repoPath = Join-Path $reposRoot $name
        $expected = $entry.commit
        if ([string]::IsNullOrWhiteSpace($expected) -and -not [string]::IsNullOrWhiteSpace($entry.tag)) {
            $state = Get-HolothecaRepoState -Path $repoPath
            $expected = ''
            if ($state.is_repo) { $expected = (Resolve-HolothecaTag -RepoPath $repoPath -Tag $entry.tag).commit }
        }
        $scope += [ordered]@{
            repo            = $name
            expected_commit = $expected
            path            = $repoPath
            recorded_match  = ''
        }
    }
}

# Tag targets: -Tag overrides the manifest tag scope.
$tagTargets = @()
$tagNames = @()
foreach ($t in @($Tag)) {
    if (-not [string]::IsNullOrWhiteSpace($t)) { $tagNames += $t.Trim() }
}
# A formal release names its tags by convention v<version> unless told
# otherwise; the label is a release decision, so it is printed, not inferred
# silently (rework item 16).
if ($tagNames.Count -eq 0 -and $resolvedKind -eq 'formal-release') {
    $pinFileForTag = Join-Path (Join-Path $reposRoot 'holotheca-dev') 'repos.yaml'
    $pinMeta = Read-HolothecaPinMeta -PinFile $pinFileForTag
    if ($null -ne $pinMeta -and -not [string]::IsNullOrWhiteSpace($pinMeta.version)) {
        $tagNames += ('v' + $pinMeta.version)
        Write-Host ('  tag label  v{0} (defaulted from repos.yaml version; override with -Tag)' -f $pinMeta.version)
    }
}
if ($tagNames.Count -gt 0) {
    foreach ($entry in $scope) {
        if ([string]::IsNullOrWhiteSpace($entry.expected_commit)) { continue }
        foreach ($tagName in $tagNames) {
            $tagTargets += [ordered]@{ repo = $entry.repo; tag = $tagName; expected_commit = $entry.expected_commit; path = $entry.path }
        }
    }
}
elseif ($null -ne $manifestData) {
    foreach ($target in @($manifestData.tag_scope)) {
        $repo = [string]$target.repo
        if ([string]::IsNullOrWhiteSpace($repo)) { continue }
        $expected = [string]$target.expected_commit
        $repoPath = $reposRoot
        foreach ($entry in $scope) { if ($entry.repo -eq $repo) { $repoPath = $entry.path; if ([string]::IsNullOrWhiteSpace($expected)) { $expected = $entry.expected_commit } } }
        $tagTargets += [ordered]@{ repo = $repo; tag = [string]$target.tag; expected_commit = $expected; path = $repoPath }
    }
}

$kindNote = Get-HolothecaKindNote -Kind $resolvedKind
Write-Host ''
Write-Host '== holotheca release gate =='
Write-Host ('  kind       {0}' -f $resolvedKind)
Write-Host ('  scope      {0} pinned repo(s), {1} deliverable(s), {2} tag target(s), from {3}' -f `
        $scope.Count, $(if ($null -ne $manifestData) { @($manifestData.deliverables).Count } else { 0 }), $tagTargets.Count, $source)
if ($kindNote) { Write-Host ('  rule set   {0}' -f $kindNote) }

# ---------------------------------------------------------------------------
# Pins and working trees
# ---------------------------------------------------------------------------
Write-Host ''
Write-Host ('== pins ({0} in scope) ==' -f $scope.Count)
$pinMatches = 0
$pinDrift = @()
$pinMissing = @()
$pinUnresolved = @()
$dirtyNames = @()
foreach ($entry in $scope) {
    $state = Get-HolothecaRepoState -Path $entry.path
    $label = $entry.repo
    if (-not $state.exists) {
        Write-Host ('  MISSING  {0,-28} path absent: {1}' -f $label, $entry.path)
        $pinMissing += $label
        continue
    }
    if (-not $state.is_repo) {
        Write-Host ('  MISSING  {0,-28} not a git checkout' -f $label)
        $pinMissing += $label
        continue
    }
    if ([string]::IsNullOrWhiteSpace($entry.expected_commit)) {
        Write-Host ('  UNKNOWN  {0,-28} pin does not resolve to a commit' -f $label)
        $pinUnresolved += $label
    }
    elseif ($state.head -eq $entry.expected_commit) {
        Write-Host ('  ok       {0,-28} {1}' -f $label, (Get-HolothecaShort $state.head))
        $pinMatches++
    }
    else {
        Write-Host ('  DRIFT    {0,-28} head={1} pinned={2}' -f $label, (Get-HolothecaShort $state.head), (Get-HolothecaShort $entry.expected_commit))
        $pinDrift += $label
    }
    if (-not $state.tree_clean) {
        Write-Host ('  DIRTY    {0,-28} {1} uncommitted path(s)' -f $label, $state.dirty_paths.Count)
        $dirtyNames += $label
    }
}

$pinStatus = 'verified'
$pinDetail = ('{0}/{1} checkouts at the pinned commit' -f $pinMatches, $scope.Count)
if ($pinDrift.Count -gt 0 -or $pinMissing.Count -gt 0 -or $pinUnresolved.Count -gt 0) {
    $pinStatus = 'failed'
    $parts = @()
    if ($pinDrift.Count -gt 0) { $parts += ('drift: ' + ($pinDrift -join ', ')) }
    if ($pinMissing.Count -gt 0) { $parts += ('missing: ' + ($pinMissing -join ', ')) }
    if ($pinUnresolved.Count -gt 0) { $parts += ('unresolved: ' + ($pinUnresolved -join ', ')) }
    $pinDetail = $pinDetail + '; ' + ($parts -join '; ')
}
Add-Check -Id 'pins' -Status $pinStatus -Requirement (Get-RequirementOrDefault $requirements 'pins' 'required') -Detail $pinDetail

if ($dirtyNames.Count -eq 0) {
    Add-Check -Id 'pins_clean' -Status 'verified' -Requirement (Get-RequirementOrDefault $requirements 'pins_clean' 'optional') -Detail 'every checkout in scope is clean'
}
else {
    Add-Check -Id 'pins_clean' -Status 'failed' -Requirement (Get-RequirementOrDefault $requirements 'pins_clean' 'optional') -Detail ('{0} checkout(s) have uncommitted changes: {1}' -f $dirtyNames.Count, ($dirtyNames -join ', '))
}

if ($null -ne $manifestData) {
    $expectedCount = 0
    if ($null -ne $manifestData.PSObject.Properties.Match('pin_set').Count -and $manifestData.pin_set) {
        $expectedCount = [int]$manifestData.pin_set.expected_count
    }
    if ($expectedCount -le 0) {
        Add-Check -Id 'pin_count' -Status 'not-required' -Requirement 'not-required' -Detail 'manifest declares no expected pin count'
    }
    elseif ($scope.Count -eq $expectedCount) {
        Add-Check -Id 'pin_count' -Status 'verified' -Requirement (Get-RequirementOrDefault $requirements 'pin_count' 'optional') -Detail ('{0} pins, expected {1}' -f $scope.Count, $expectedCount)
    }
    else {
        Add-Check -Id 'pin_count' -Status 'failed' -Requirement (Get-RequirementOrDefault $requirements 'pin_count' 'optional') -Detail ('{0} pins in the manifest, expected {1}' -f $scope.Count, $expectedCount)
    }
}
else {
    Add-Check -Id 'pin_count' -Status 'not-required' -Requirement 'not-required' -Detail 'no manifest: no declared pin count to compare against'
}

# ---------------------------------------------------------------------------
# dev commit
# ---------------------------------------------------------------------------
$devRequirement = Get-RequirementOrDefault $requirements 'dev_commit' 'optional'
if ($null -ne $manifestData) {
    $recordedDev = ''
    if ($null -ne $manifestData.PSObject.Properties.Match('dev_commit').Count -and $manifestData.dev_commit) {
        $recordedDev = [string]$manifestData.dev_commit.value
    }
    if ([string]::IsNullOrWhiteSpace($recordedDev)) {
        Add-Check -Id 'dev_commit' -Status 'unverified' -Requirement $devRequirement -Detail 'the manifest records a blank dev commit'
    }
    else {
        $live = Get-HolothecaDevCommit -Workspace $workspace -Kind $resolvedKind -DevCommitOverride $recordedDev -ManifestPath $manifestPath
        Add-Check -Id 'dev_commit' -Status $live.status -Requirement $devRequirement -Detail $live.detail
    }
}
else {
    $live = Get-HolothecaDevCommit -Workspace $workspace -Kind $resolvedKind
    Add-Check -Id 'dev_commit' -Status $live.status -Requirement $devRequirement -Detail ('live holotheca-dev: ' + $live.detail)
}

# ---------------------------------------------------------------------------
# Artifact digests (manifest mode only: without a manifest there is no scope)
# ---------------------------------------------------------------------------
if ($null -eq $manifestData) {
    Add-Check -Id 'artifacts' -Status 'not-required' -Requirement 'not-required' -Detail 'no manifest: artifact digests are not in scope'
}
else {
    $artifactRequirement = Get-RequirementOrDefault $requirements 'artifacts' 'required'
    $deliverables = @($manifestData.deliverables)
    if ($deliverables.Count -eq 0) {
        Add-Check -Id 'artifacts' -Status 'unverified' -Requirement $artifactRequirement -Detail 'the manifest records no deliverables'
    }
    else {
        Write-Host ''
        Write-Host ('== artifacts ({0} in scope) ==' -f $deliverables.Count)
        $artifactOk = 0
        $artifactBad = @()
        $artifactUnknown = @()
        foreach ($item in $deliverables) {
            $name = [string]$item.name
            $recorded = [string]$item.sha256
            $path = ([string]$item.path) -replace '/', '\'
            if (-not [System.IO.Path]::IsPathRooted($path)) { $path = Join-Path $workspace $path }
            if (-not (Test-Path -LiteralPath $path)) {
                Write-Host ('  MISSING  {0,-24} {1}' -f $name, (Get-HolothecaRelativePath -Base $workspace -Path $path))
                $artifactUnknown += $name
                continue
            }
            if ([string]::IsNullOrWhiteSpace($recorded)) {
                Write-Host ('  UNKNOWN  {0,-24} manifest records no digest' -f $name)
                $artifactUnknown += $name
                continue
            }
            $actual = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLower()
            if ($actual -eq $recorded.ToLower()) {
                Write-Host ('  ok       {0,-24} {1}' -f $name, (Get-HolothecaShort $actual))
                $artifactOk++
            }
            else {
                Write-Host ('  MISMATCH {0,-24} recorded={1} actual={2}' -f $name, (Get-HolothecaShort $recorded), (Get-HolothecaShort $actual))
                $artifactBad += $name
            }
        }
        $artDetail = ('{0}/{1} digests match' -f $artifactOk, $deliverables.Count)
        if ($artifactBad.Count -gt 0) {
            Add-Check -Id 'artifacts' -Status 'failed' -Requirement $artifactRequirement -Detail ($artDetail + '; digest mismatch: ' + ($artifactBad -join ', '))
        }
        elseif ($artifactUnknown.Count -gt 0 -and $artifactRequirement -eq 'required') {
            Add-Check -Id 'artifacts' -Status 'failed' -Requirement $artifactRequirement -Detail ($artDetail + '; missing or unrecorded: ' + ($artifactUnknown -join ', '))
        }
        elseif ($artifactUnknown.Count -gt 0) {
            Add-Check -Id 'artifacts' -Status 'unverified' -Requirement $artifactRequirement -Detail ($artDetail + '; missing or unrecorded: ' + ($artifactUnknown -join ', '))
        }
        else {
            Add-Check -Id 'artifacts' -Status 'verified' -Requirement $artifactRequirement -Detail $artDetail
        }
    }
}

# ---------------------------------------------------------------------------
# Toolchain
# ---------------------------------------------------------------------------
$expectedZig = ''
if ($null -ne $manifestData -and $null -ne $manifestData.PSObject.Properties.Match('toolchain').Count -and $manifestData.toolchain) {
    $expectedZig = [string]$manifestData.toolchain.zig.version
}
if ([string]::IsNullOrWhiteSpace($expectedZig)) {
    $pinFileForMeta = Join-Path (Join-Path $reposRoot 'holotheca-dev') 'repos.yaml'
    if (Test-Path -LiteralPath $pinFileForMeta) {
        $expectedZig = (Read-HolothecaPinMeta -PinFile $pinFileForMeta).zig
    }
}
$toolchain = Get-HolothecaToolchain -ExpectedZig $expectedZig
$tcStatus = 'verified'
$tcDetail = ('zig {0}' -f $toolchain.zig.version)
if ($toolchain.zig.status -eq 'verified') {
    $tcDetail = ('zig {0} matches the recorded toolchain' -f $toolchain.zig.version)
}
elseif ($toolchain.zig.status -eq 'mismatch') {
    $tcStatus = 'failed'
    $tcDetail = $toolchain.zig.detail
}
else {
    $tcStatus = 'unverified'
    $tcDetail = $toolchain.zig.detail
}
if ($toolchain.os.status -ne 'verified' -and $tcStatus -eq 'verified') { $tcStatus = 'unverified'; $tcDetail = $tcDetail + '; ' + $toolchain.os.detail }
Add-Check -Id 'toolchain' -Status $tcStatus -Requirement (Get-RequirementOrDefault $requirements 'toolchain' 'optional') -Detail $tcDetail

# ---------------------------------------------------------------------------
# Tags
# ---------------------------------------------------------------------------
Write-Host ''
Write-Host ('== tags ({0} target(s), remote probe {1}) ==' -f $tagTargets.Count, $(if ($NoRemote) { 'disabled (-NoRemote)' } else { 'enabled' }))
$tagRequirement = Get-RequirementOrDefault $requirements 'tags' 'not-required'
# Declaring a tag is a claim that it exists and points at the pin. A candidate
# that declares none is fine; one that declares a label and gets it wrong must
# fail (rework item 17). Only "no declaration in scope" stays non-gating.
if ($tagTargets.Count -gt 0 -and $tagRequirement -eq 'not-required') {
    $tagRequirement = 'required'
}
if ($tagTargets.Count -eq 0) {
    $tagStatus = 'not-required'
    $tagDetail = 'no tag targets in scope: this stage verifies pins only'
    if ($tagRequirement -eq 'required') {
        $tagStatus = 'unverified'
        $tagDetail = 'this kind requires target tags, but the scope declares none: pass -Tag <label> or write a manifest with -Tag'
    }
    Write-Host ('  none: {0}' -f $tagDetail)
}
else {
    $tagOk = 0
    $tagFailed = @()
    $tagUnverified = @()
    foreach ($target in $tagTargets) {
        $verdict = Test-HolothecaTagPoint -RepoPath $target.path -Tag $target.tag -ExpectedCommit $target.expected_commit -NoRemote:$NoRemote
        switch ($verdict.status) {
            'ok' {
                $tagOk++
                Write-Host ('  ok            {0,-24} {1} -> {2}' -f $target.repo, $target.tag, $verdict.actual_short)
            }
            'mismatch' {
                $tagFailed += ('{0} {1}' -f $target.repo, $target.tag)
                Write-Host ('  MISMATCH      {0,-24} {1} resolves to {2}, expected {3}' -f $target.repo, $target.tag, $verdict.actual_short, $verdict.expected_short)
            }
            'local-missing' {
                $tagFailed += ('{0} {1}' -f $target.repo, $target.tag)
                Write-Host ('  MISSING       {0,-24} {1} -> {2}' -f $target.repo, $target.tag, $verdict.detail)
            }
            'not-fetched' {
                $tagFailed += ('{0} {1}' -f $target.repo, $target.tag)
                Write-Host ('  NOT-FETCHED   {0,-24} {1} -> {2}; run: {3}' -f $target.repo, $target.tag, $verdict.detail, $verdict.remediation)
            }
            default {
                $tagUnverified += ('{0} {1}' -f $target.repo, $target.tag)
                Write-Host ('  UNVERIFIED    {0,-24} {1}; {2}' -f $target.repo, $target.tag, $verdict.detail)
            }
        }
    }
    $tagDetail = ('{0}/{1} tag target(s) resolve to the pinned commit' -f $tagOk, $tagTargets.Count)
    if ($tagFailed.Count -gt 0) {
        Add-Check -Id 'tags' -Status 'failed' -Requirement $tagRequirement -Detail ($tagDetail + '; not resolved: ' + ($tagFailed -join ', '))
    }
    elseif ($tagUnverified.Count -gt 0) {
        Add-Check -Id 'tags' -Status 'unverified' -Requirement $tagRequirement -Detail ($tagDetail + '; unverified: ' + ($tagUnverified -join ', '))
    }
    else {
        Add-Check -Id 'tags' -Status 'verified' -Requirement $tagRequirement -Detail $tagDetail
    }
    if ($tagTargets.Count -gt 0) {
        # fall through: the check was added above
    }
}
if ($tagTargets.Count -eq 0) {
    Add-Check -Id 'tags' -Status $tagStatus -Requirement $tagRequirement -Detail $tagDetail
}

# ---------------------------------------------------------------------------
# Candidate delivery record: the exact files the candidate declares, described
# in the same shape as a cold build record. Without this, two builds could agree
# with each other while both disagree with the candidate (round-4 audit P1).
# ---------------------------------------------------------------------------
$deliveryPaths = @()
$deliveryProblems = @()
$candidateBuildDir = ''
$candidateDelivery = $null
if ($null -ne $manifestData) {
    foreach ($deliverable in @($manifestData.deliverables)) {
        if ($null -eq $deliverable) { continue }
        $buildPath = [string]$deliverable.build_path
        if ([string]::IsNullOrWhiteSpace($buildPath)) {
            $deliveryProblems += ('deliverable {0} has no build_path' -f [string]$deliverable.path)
            continue
        }
        $deliveryPaths += (($buildPath -replace '\\', '/').TrimStart('/'))
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$manifestData.workspace.build_dir)) {
        $candidateBuildDir = [string]$manifestData.workspace.build_dir
    }
    else {
        $candidateBuildDir = Join-Path $workspace '.work\build'
    }
    if ($deliveryPaths.Count -gt 0) {
        $candidateDelivery = Get-HolothecaDeliveryRecord -BuildDir $candidateBuildDir -Paths $deliveryPaths
    }
}

function Test-HolothecaColdRecordPair {
    param([string]$Label, $Run1, $Run2)
    $problems = @()
    $comparisons = @()
    if ($null -eq $manifestData) {
        $problems += 'a formal R4 needs a candidate manifest to compare against'
    }
    if ($null -eq $candidateDelivery -or $deliveryPaths.Count -eq 0) {
        $problems += 'the candidate declares no comparable delivery paths'
    }
    if ($null -eq $Run1 -or $null -eq $Run2) {
        $problems += ('{0}: both structured records are required' -f $Label)
        return [ordered]@{ status = 'unverified'; problems = $problems; comparisons = @() }
    }
    # Candidate and the two runs must be three physically distinct build
    # directories. Comparing paths as strings misses trailing separators, `..`,
    # 8.3 names, junctions and case variants, so compare resolved identities.
    $directoryLabels = @(
        [ordered]@{ label = 'candidate'; path = $candidateBuildDir },
        [ordered]@{ label = 'run 1'; path = $(if (-not [string]::IsNullOrWhiteSpace([string]$Run1.root)) { Join-Path ([string]$Run1.root) '.work\build' } else { '' }) },
        [ordered]@{ label = 'run 2'; path = $(if (-not [string]::IsNullOrWhiteSpace([string]$Run2.root)) { Join-Path ([string]$Run2.root) '.work\build' } else { '' }) }
    )
    $seenDirectories = @{}
    foreach ($item in $directoryLabels) {
        if ([string]::IsNullOrWhiteSpace([string]$item.path)) {
            $problems += ('{0}: no build directory recorded' -f $item.label)
            continue
        }
        if (-not (Test-Path -LiteralPath $item.path)) {
            $problems += ('{0}: build directory is missing: {1}' -f $item.label, $item.path)
            continue
        }
        $identity = Get-HolothecaDirectoryIdentity -Path $item.path
        if ($seenDirectories.ContainsKey($identity)) {
            $problems += ('{0} and {1} point at the same build directory' -f
                $seenDirectories[$identity], $item.label)
        }
        else {
            $seenDirectories[$identity] = $item.label
        }
    }
    if ([string]::IsNullOrWhiteSpace([string]$Run1.run_id) -or
        [string]::IsNullOrWhiteSpace([string]$Run2.run_id)) {
        $problems += 'a run record has no run_id'
    }
    elseif ([string]$Run1.run_id -eq [string]$Run2.run_id) {
        $problems += 'both records share a run_id; two distinct runs are required'
    }
    if ([string]$Run1.gate -ne 'full' -or [string]$Run2.gate -ne 'full') {
        $problems += 'a record came from a skipped gate'
    }
    $exit1 = [int64]0
    $exit2 = [int64]0
    if (-not (Test-HolothecaRecordField $Run1 'gate_exit') -or
        -not (Test-HolothecaRecordField $Run2 'gate_exit')) {
        $problems += 'a record has no gate_exit'
    }
    elseif (-not [int64]::TryParse([string]$Run1.gate_exit, [ref]$exit1) -or
            -not [int64]::TryParse([string]$Run2.gate_exit, [ref]$exit2)) {
        $problems += 'a record gate_exit is not an integer'
    }
    elseif ($exit1 -ne 0 -or $exit2 -ne 0) {
        $problems += ('a recorded run did not exit 0 ({0}/{1})' -f $exit1, $exit2)
    }
    $count1 = @(Get-HolothecaRecordKeys $Run1.artifacts).Count
    $count2 = @(Get-HolothecaRecordKeys $Run2.artifacts).Count
    if ($count1 -eq 0 -or $count2 -eq 0) {
        $problems += 'a recorded run produced no artifacts'
    }
    if (-not [string]::IsNullOrWhiteSpace($candidateDigest)) {
        if ([string]::IsNullOrWhiteSpace([string]$Run1.candidate_digest) -or
            [string]::IsNullOrWhiteSpace([string]$Run2.candidate_digest)) {
            $problems += 'a structured record does not name a candidate'
        }
        elseif ([string]$Run1.candidate_digest -ne $candidateDigest -or
                [string]$Run2.candidate_digest -ne $candidateDigest) {
            $problems += 'a record belongs to another candidate'
        }
    }
    foreach ($pair in @(@('run 1', $Run1), @('run 2', $Run2))) {
        $retained = Test-HolothecaRecordAgainstFiles -Record $pair[1]
        if ($retained.status -ne 'verified') {
            $problems += ('{0}: retained files do not prove the record: {1}' -f $pair[0], $retained.detail)
        }
        $context = Test-HolothecaBuildContext -Manifest $manifestData -Record $pair[1]
        if ($context.status -ne 'verified') {
            foreach ($problem in $context.problems) {
                $problems += ('{0}: {1}' -f $pair[0], $problem)
            }
        }
        if ($null -ne $candidateDelivery) {
            $delivery = Compare-HolothecaDeliveryRecord -CandidateRecord $candidateDelivery `
                -BuildRecord $pair[1].artifacts -Scope $deliveryPaths
            $comparisons += [ordered]@{ run = $pair[0]; result = $delivery }
            if ($delivery.status -ne 'verified') {
                $problems += ('{0}: candidate comparison failed: {1}' -f $pair[0], $delivery.detail)
            }
        }
    }
    $status = 'verified'
    if ($problems.Count -gt 0) { $status = 'unverified' }
    return [ordered]@{ status = $status; problems = $problems; comparisons = $comparisons }
}

# ---------------------------------------------------------------------------
# Cold start: run it, or report it as unverified. Never assume it.
# ---------------------------------------------------------------------------
$coldRequirement = Get-RequirementOrDefault $requirements 'cold_start' 'optional'
$formalCold = ($resolvedKind -eq 'formal-release')
if (-not $SkipCold) {
    $coldScript = Join-Path $PSScriptRoot 'check-cold.ps1'
    Write-Host ''
    Write-Host '== cold start =='
    if (-not (Test-Path -LiteralPath $coldScript)) {
        Add-Check -Id 'cold_start' -Status 'unverified' -Requirement $coldRequirement -Detail ('check-cold.ps1 not found at {0}' -f $coldScript)
        Write-Host '  UNVERIFIED: check-cold.ps1 not found'
    }
    elseif (-not (Test-Path -LiteralPath $reposRoot)) {
        Add-Check -Id 'cold_start' -Status 'unverified' -Requirement $coldRequirement -Detail ('no repos directory under {0}' -f $workspace)
        Write-Host '  UNVERIFIED: no repos directory to clone from'
    }
    elseif ($formalCold) {
        # R4 requires TWO different clean build runs, compared on normalized
        # content while raw digests stay the delivery identity.
        if (-not [string]::IsNullOrWhiteSpace($EvidenceDir)) {
            if ([System.IO.Path]::IsPathRooted($EvidenceDir)) {
                $r4Root = [System.IO.Path]::GetFullPath($EvidenceDir)
            }
            else {
                $r4Root = [System.IO.Path]::GetFullPath((Join-Path $workspace $EvidenceDir))
            }
        }
        else {
            $r4Root = Join-Path $workspace ('.work\r4\{0}-{1}' -f
                (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss'), $PID)
        }
        New-Item -ItemType Directory -Force -Path $r4Root | Out-Null
        $run1Path = Join-Path $r4Root 'run1.json'
        $run2Path = Join-Path $r4Root 'run2.json'
        $args1 = @('-RecordArtifacts', $run1Path, '-Keep')
        if (-not [string]::IsNullOrWhiteSpace($candidateDigest)) { $args1 += @('-CandidateDigest', $candidateDigest) }
        $out1 = & $coldScript @args1 2>&1
        $code1 = $LASTEXITCODE
        foreach ($line in @($out1)) { Write-Host ('  {0}' -f $line) }

        $args2 = @('-CompareArtifacts', $run1Path, '-RecordArtifacts', $run2Path, '-Keep')
        if (-not [string]::IsNullOrWhiteSpace($candidateDigest)) { $args2 += @('-CandidateDigest', $candidateDigest) }
        $out2 = & $coldScript @args2 2>&1
        $code2 = $LASTEXITCODE
        foreach ($line in @($out2)) { Write-Host ('  {0}' -f $line) }

        $run1 = $null
        $run2 = $null
        if (Test-Path -LiteralPath $run1Path) {
            $run1 = (Get-Content -LiteralPath $run1Path -Raw -Encoding UTF8) | ConvertFrom-Json
        }
        if (Test-Path -LiteralPath $run2Path) {
            $run2 = (Get-Content -LiteralPath $run2Path -Raw -Encoding UTF8) | ConvertFrom-Json
        }
        $pair = Test-HolothecaColdRecordPair -Label 'r4' -Run1 $run1 -Run2 $run2
        $problems = @()
        if ($code1 -ne 0) { $problems += ('run 1 exited {0}' -f $code1) }
        if ($code2 -ne 0) { $problems += ('run 2 exited {0}' -f $code2) }
        if ($null -eq $run1) { $problems += 'run 1 wrote no structured record' }
        if ($null -eq $run2) { $problems += 'run 2 wrote no structured record' }
        $problems += @($pair.problems)
        $comparison = [ordered]@{
            status      = $(if ($problems.Count -eq 0) { 'verified' } else { 'failed' })
            problems    = @($problems)
            comparisons = @($pair.comparisons)
            candidate_build_dir = $candidateBuildDir
            delivery_scope = @($deliveryPaths)
        }
        $json = ([ordered]@{
            candidate_digest = $candidateDigest
            comparator       = 'Compare-HolothecaDeliveryRecord + Test-HolothecaBuildContext'
            comparison       = $comparison
        } | ConvertTo-Json -Depth 12)
        [System.IO.File]::WriteAllText((Join-Path $r4Root 'comparison.json'), ($json + "`n"),
            (New-Object System.Text.UTF8Encoding($false)))
        if ($problems.Count -eq 0) {
            Add-Check -Id 'cold_start' -Status 'verified' -Requirement $coldRequirement -Detail ('two distinct full clean runs, both compared with candidate {0} deliverable(s); evidence kept in {1}' -f
                $deliveryPaths.Count, $r4Root)
        }
        else {
            Add-Check -Id 'cold_start' -Status 'failed' -Requirement $coldRequirement -Detail ('R4 two-run check failed: ' + ($problems -join '; ') + ('; evidence in {0}' -f $r4Root))
        }
    }
    else {
        $coldOutput = & $coldScript 2>&1
        $coldCode = $LASTEXITCODE
        foreach ($line in @($coldOutput)) { Write-Host ('  {0}' -f $line) }
        if ($coldCode -eq 0) {
            Add-Check -Id 'cold_start' -Status 'verified' -Requirement $coldRequirement -Detail 'check-cold.ps1 exited 0 in this run'
        }
        else {
            Add-Check -Id 'cold_start' -Status 'failed' -Requirement $coldRequirement -Detail ('check-cold.ps1 exited {0} in this run' -f $coldCode)
        }
    }
}
else {
    $coldProblems = @()
    if ($formalCold) {
        # A formal R4 cannot be established from log text alone: require the two
        # structured records, each carrying pins/dev/toolchain/build parameters
        # and the per-artifact canonical digests.
        if ([string]::IsNullOrWhiteSpace($ColdRecord) -or
            [string]::IsNullOrWhiteSpace($ColdRecord2)) {
            $coldProblems += 'a formal R4 needs two structured build records (-ColdRecord and -ColdRecord2), not just logs'
        }
        else {
            $record1Path = $ColdRecord
            $record2Path = $ColdRecord2
            if (-not [System.IO.Path]::IsPathRooted($record1Path)) { $record1Path = Join-Path $workspace $record1Path }
            if (-not [System.IO.Path]::IsPathRooted($record2Path)) { $record2Path = Join-Path $workspace $record2Path }
            $run1 = $null
            $run2 = $null
            if (Test-Path -LiteralPath $record1Path) {
                $run1 = (Get-Content -LiteralPath $record1Path -Raw -Encoding UTF8) | ConvertFrom-Json
            }
            else { $coldProblems += ('run 1 record not found: {0}' -f $record1Path) }
            if (Test-Path -LiteralPath $record2Path) {
                $run2 = (Get-Content -LiteralPath $record2Path -Raw -Encoding UTF8) | ConvertFrom-Json
            }
            else { $coldProblems += ('run 2 record not found: {0}' -f $record2Path) }
            $pair = Test-HolothecaColdRecordPair -Label 'external evidence' -Run1 $run1 -Run2 $run2
            $coldProblems += @($pair.problems)
            $evidenceRoot = $EvidenceDir
            if ([string]::IsNullOrWhiteSpace($evidenceRoot)) {
                $evidenceRoot = Join-Path $workspace ('.work\r4\evidence-{0}-{1}' -f
                    (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss'), $PID)
            }
            elseif (-not [System.IO.Path]::IsPathRooted($evidenceRoot)) {
                $evidenceRoot = Join-Path $workspace $evidenceRoot
            }
            New-Item -ItemType Directory -Force -Path $evidenceRoot | Out-Null
            foreach ($pairPath in @(@($record1Path, 'run1.json'), @($record2Path, 'run2.json'))) {
                if (Test-Path -LiteralPath $pairPath[0]) {
                    $target = Join-Path $evidenceRoot $pairPath[1]
                    if ([System.IO.Path]::GetFullPath($pairPath[0]) -ne [System.IO.Path]::GetFullPath($target)) {
                        Copy-Item -LiteralPath $pairPath[0] -Destination $target -Force
                    }
                }
            }
            $json = ([ordered]@{
                candidate_digest = $candidateDigest
                comparator       = 'Compare-HolothecaDeliveryRecord + Test-HolothecaBuildContext'
                comparison       = [ordered]@{
                    status      = $(if ($coldProblems.Count -eq 0) { 'verified' } else { 'failed' })
                    problems    = @($coldProblems)
                    comparisons = @($pair.comparisons)
                    records     = @($record1Path, $record2Path)
                    delivery_scope = @($deliveryPaths)
                }
            } | ConvertTo-Json -Depth 12)
            [System.IO.File]::WriteAllText((Join-Path $evidenceRoot 'comparison.json'), ($json + "`n"),
                (New-Object System.Text.UTF8Encoding($false)))
            Write-Host ('  structured records compared; evidence kept in {0}' -f $evidenceRoot)
        }
    }
    else {
        $evidence = Test-HolothecaEvidenceLog -Path $ColdEvidence -ExpectedLastLine @('check-cold: ok') -ExpectedCandidateDigest $candidateDigest
        if ($evidence.status -ne 'verified') {
            $coldProblems += ('run 1: ' + $evidence.detail)
        }
        if ($coldProblems.Count -eq 0) {
            Add-Check -Id 'cold_start' -Status 'verified' -Requirement $coldRequirement -Detail ('-SkipCold; attested by log {0} (sha256 {1}): {2}' -f $evidence.path, (Get-HolothecaShort $evidence.sha256), $evidence.detail)
        }
        else {
            Add-Check -Id 'cold_start' -Status 'unverified' -Requirement $coldRequirement -Detail ('skipped (-SkipCold): not checked in this run; {0}' -f ($coldProblems -join '; '))
        }
    }
    if ($formalCold) {
        if ($coldProblems.Count -eq 0) {
            Add-Check -Id 'cold_start' -Status 'verified' -Requirement $coldRequirement -Detail ('-SkipCold; two structured records compared with the candidate ({0} deliverable(s))' -f $deliveryPaths.Count)
        }
        elseif ([string]::IsNullOrWhiteSpace($ColdRecord) -or [string]::IsNullOrWhiteSpace($ColdRecord2)) {
            Add-Check -Id 'cold_start' -Status 'unverified' -Requirement $coldRequirement -Detail ('skipped (-SkipCold): not checked in this run; {0}' -f ($coldProblems -join '; '))
        }
        else {
            Add-Check -Id 'cold_start' -Status 'failed' -Requirement $coldRequirement -Detail ('structured R4 records rejected: ' + ($coldProblems -join '; '))
        }
    }
}

# ---------------------------------------------------------------------------
# Signing: same rule.
# ---------------------------------------------------------------------------
$signRequirement = Get-RequirementOrDefault $requirements 'signing' 'optional'
$signStatus = 'unverified'
$signDetail = ''
if ($SkipSignature) {
    $signStatus = 'unverified'
    $signDetail = 'skipped (-SkipSignature): not checked in this run'
}
elseif (-not [string]::IsNullOrWhiteSpace($SignatureEvidence)) {
    $evidence = Test-HolothecaEvidenceLog -Path $SignatureEvidence -ExpectedLastLine @('sign-release: verified') -ExpectedCandidateDigest $candidateDigest
    $signStatus = $evidence.status
    $signDetail = ('attested by log {0} (sha256 {1}): {2}' -f $evidence.path, (Get-HolothecaShort $evidence.sha256), $evidence.detail)
}
elseif (-not [string]::IsNullOrWhiteSpace($env:HOLOTHECA_PUBLIC_KEY)) {
    $signScript = Join-Path $PSScriptRoot 'sign-release.ps1'
    $buildDir = Join-Path $workspace '.work\build'
    Write-Host ''
    Write-Host '== signatures =='
    try {
        $signOutput = & $signScript -Verify $env:HOLOTHECA_PUBLIC_KEY -Build $buildDir 2>&1
        $signCode = $LASTEXITCODE
        foreach ($line in @($signOutput)) { Write-Host ('  {0}' -f $line) }
        if ($signCode -eq 0) {
            $signStatus = 'verified'
            $signDetail = 'sign-release.ps1 -Verify exited 0 in this run'
        }
        else {
            $signStatus = 'failed'
            $signDetail = ('sign-release.ps1 -Verify exited {0} in this run' -f $signCode)
        }
    }
    catch {
        $signStatus = 'unverified'
        $signDetail = ('signature verification could not run: {0}' -f $_.Exception.Message)
        Write-Host ('  UNVERIFIED: {0}' -f $signDetail)
    }
}
else {
    $signStatus = 'unverified'
    $signDetail = 'no HOLOTHECA_PUBLIC_KEY and no -SignatureEvidence log: not checked in this run'
}
Add-Check -Id 'signing' -Status $signStatus -Requirement $signRequirement -Detail $signDetail

# ---------------------------------------------------------------------------
# Verdict. A check only gates when its requirement is 'required'.
# ---------------------------------------------------------------------------
$failedRequired = @()
$unverifiedRequired = @()
$findings = @()
$verifiedCount = 0
$notRequiredCount = 0
foreach ($check in $script:checks) {
    if ($check.status -eq 'verified') { $verifiedCount++ }
    if ($check.status -eq 'not-required' -or $check.status -eq 'not-applicable') { $notRequiredCount++ }
    if ($check.requirement -ne 'required') {
        if ($check.status -eq 'failed') {
            $findings += ('{0} failed' -f $check.id)
        }
        continue
    }
    if ($check.status -eq 'failed') { $failedRequired += $check }
    elseif ($check.status -eq 'unverified') { $unverifiedRequired += $check }
}

Write-Host ''
Write-Host '== checks =='
foreach ($check in $script:checks) {
    $mark = $check.status.ToUpper()
    $suffix = ''
    if ($check.requirement -ne 'required' -and $check.status -ne 'verified' -and $check.status -ne 'not-required' -and $check.status -ne 'not-applicable') {
        $suffix = (' (not gating for {0})' -f $resolvedKind)
    }
    Write-Host ('  {0,-14} {1,-14}{2} {3}' -f $mark, $check.id, $suffix, $check.detail)
}

$unverifiedAll = @()
foreach ($check in $script:checks) {
    if ($check.status -eq 'unverified') { $unverifiedAll += $check.id }
}

Write-Host ''
if ($failedRequired.Count -gt 0) {
    Write-Host '== release gate: FAIL =='
    foreach ($check in $failedRequired) { Write-Host ('  - {0}: {1}' -f $check.id, $check.detail) }
    if ($unverifiedAll.Count -gt 0) {
        Write-Host ('  also unverified: {0}' -f ($unverifiedAll -join ', '))
    }
    Write-Host ('check-release: FAIL ({0} required check(s) failed)' -f $failedRequired.Count)
    exit 1
}
if ($unverifiedRequired.Count -gt 0) {
    Write-Host '== release gate: INCOMPLETE =='
    foreach ($check in $unverifiedRequired) { Write-Host ('  - {0}: {1}' -f $check.id, $check.detail) }
    Write-Host ('check-release: INCOMPLETE ({0} required check(s) NOT verified; nothing is claimed about them)' -f $unverifiedRequired.Count)
    exit 2
}

if ($unverifiedAll.Count -eq 0 -and $findings.Count -eq 0) {
    Write-Host ('== release gate: PASS ({0} check(s) verified) ==' -f $verifiedCount)
    Write-Host 'check-release: PASS'
    exit 0
}

Write-Host '== release gate: PASS (PARTIAL) =='
if ($unverifiedAll.Count -gt 0) {
    Write-Host ('  NOT verified in this run: {0}' -f ($unverifiedAll -join ', '))
}
if ($findings.Count -gt 0) {
    Write-Host ('  recorded but not gating for {0}: {1}' -f $resolvedKind, ($findings -join ', '))
}
Write-Host ('check-release: PASS (PARTIAL) - {0} check(s) NOT verified: {1}' -f $unverifiedAll.Count, ($unverifiedAll -join ', '))
Write-Host '  this result does not attest any check listed above'
exit 0
