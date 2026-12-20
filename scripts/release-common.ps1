# SPDX-License-Identifier: Apache-2.0
# Shared helpers for the M2b release tooling (plan section 6, R2 and R3):
#   scripts/write-candidate.ps1    writes the candidate manifest
#   scripts/check-release.ps1      the release gate
#   scripts/test-release-gate.ps1  temp-repo positive/negative harness
#
# Dot-source this file. Every helper returns a hashtable and does not throw for
# an expected failure: a fact that could not be checked comes back as
# status = 'unverified' together with a reason, so no caller can drop it
# silently. Nothing in here modifies a repository, creates a tag, pushes, or
# writes inside a checkout except when the caller names an output path.
#
# ASCII ONLY, on purpose: Windows PowerShell 5.1 decodes a BOM-less .ps1 as
# ANSI, so one non-ASCII literal can break parsing in one of the two shells.

$script:HolothecaManifestSchema = 'holotheca.candidate-manifest/v1'
$script:HolothecaKinds = @('development-snapshot', 'release-candidate', 'formal-release')

function Get-HolothecaShort {
    param([string]$Value)
    if ([string]::IsNullOrEmpty($Value)) { return '<none>' }
    if ($Value.Length -le 12) { return $Value }
    return $Value.Substring(0, 12)
}

function Get-HolothecaStringSha256 {
    param([string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
        $hash = $sha.ComputeHash($bytes)
        return (([System.BitConverter]::ToString($hash)) -replace '-', '').ToLower()
    }
    finally {
        $sha.Dispose()
    }
}

function Write-HolothecaTextFile {
    # UTF-8 without BOM, deterministic newlines left as supplied.
    param([string]$Path, [string]$Text)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $encoding = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Text, $encoding)
}

function Get-HolothecaRelativePath {
    param([string]$Base, [string]$Path)
    $baseFull = [System.IO.Path]::GetFullPath($Base)
    if (-not $baseFull.EndsWith([System.IO.Path]::DirectorySeparatorChar)) {
        $baseFull = $baseFull + [System.IO.Path]::DirectorySeparatorChar
    }
    $pathFull = [System.IO.Path]::GetFullPath($Path)
    if ($pathFull.StartsWith($baseFull, [System.StringComparison]::OrdinalIgnoreCase)) {
        return ($pathFull.Substring($baseFull.Length) -replace '\\', '/')
    }
    return ($pathFull -replace '\\', '/')
}

function Resolve-HolothecaWorkspace {
    # Default layout: <workspace>\repos\holotheca-dev\scripts\*.ps1
    param([string]$Workspace = '')
    if ([string]::IsNullOrWhiteSpace($Workspace)) {
        $dev = Split-Path -Parent $PSScriptRoot
        $repos = Split-Path -Parent $dev
        return (Split-Path -Parent $repos)
    }
    return [System.IO.Path]::GetFullPath($Workspace)
}

# ---------------------------------------------------------------------------
# Requirements per deliverable kind (plan R2: three kinds, three rule sets).
# value: 'required' | 'optional' | 'not-required' | 'recorded'
# 'recorded' means: record the digest, but do not fail the gate if it drifted.
# ---------------------------------------------------------------------------
function Get-HolothecaKindRequirements {
    param([Parameter(Mandatory = $true)][string]$Kind)
    switch ($Kind) {
        'development-snapshot' {
            return [ordered]@{
                pins       = 'required'
                pins_clean = 'optional'
                pin_count  = 'optional'
                dev_commit = 'optional'
                artifacts  = 'recorded'
                toolchain  = 'optional'
                tags       = 'not-required'
                cold_start = 'optional'
                signing    = 'optional'
            }
        }
        'release-candidate' {
            return [ordered]@{
                pins       = 'required'
                pins_clean = 'required'
                pin_count  = 'required'
                dev_commit = 'required'
                artifacts  = 'required'
                toolchain  = 'required'
                tags       = 'not-required'
                cold_start = 'optional'
                signing    = 'optional'
            }
        }
        'formal-release' {
            return [ordered]@{
                pins       = 'required'
                pins_clean = 'required'
                pin_count  = 'required'
                dev_commit = 'required'
                artifacts  = 'required'
                toolchain  = 'required'
                tags       = 'required'
                cold_start = 'required'
                signing    = 'required'
            }
        }
        default { return $null }
    }
}

function Get-HolothecaKindNote {
    param([string]$Kind)
    switch ($Kind) {
        'development-snapshot' {
            return 'Development snapshot: records what this machine built and could not verify. Tags are not in scope and pin drift is the only hard failure.'
        }
        'release-candidate' {
            return 'Release candidate: pins, clean trees, toolchain and artifact digests must verify. Formal tags are NOT required; cold start and signing are recorded but may stay unverified.'
        }
        'formal-release' {
            return 'Formal release: pins, clean trees, toolchain, artifact digests, every target tag, cold start and signing are all required to verify.'
        }
        default { return '' }
    }
}

# ---------------------------------------------------------------------------
# repos.yaml: line-oriented parse of "  <repo>:" blocks with "    commit:" etc.
# ---------------------------------------------------------------------------
function Read-HolothecaPins {
    param([Parameter(Mandatory = $true)][string]$PinFile)
    $result = [ordered]@{}
    if (-not (Test-Path -LiteralPath $PinFile)) { return $result }
    $current = $null
    foreach ($line in (Get-Content -LiteralPath $PinFile -Encoding UTF8)) {
        if ($line -match '^  ([A-Za-z0-9._-]+):\s*$') {
            $current = $Matches[1]
            if (-not $result.Contains($current)) {
                $result[$current] = [ordered]@{ kind = ''; commit = ''; tag = '' }
            }
            continue
        }
        if ($null -ne $current -and $line -match '^\s{4}([A-Za-z0-9._-]+):\s*(\S+)\s*$') {
            $key = $Matches[1]
            if ($key -eq 'commit' -or $key -eq 'tag' -or $key -eq 'kind') {
                $result[$current][$key] = $Matches[2]
            }
        }
    }
    return $result
}

function Read-HolothecaPinMeta {
    param([Parameter(Mandatory = $true)][string]$PinFile)
    $meta = [ordered]@{ version = ''; state = ''; zig = ''; abi = ''; updated = '' }
    if (-not (Test-Path -LiteralPath $PinFile)) { return $meta }
    foreach ($line in (Get-Content -LiteralPath $PinFile -Encoding UTF8)) {
        if ($line -match '^(version|state|zig|abi|updated):\s*(\S+)\s*$') {
            $meta[$Matches[1]] = $Matches[2]
        }
    }
    return $meta
}

# ---------------------------------------------------------------------------
# Read-only git helpers. GIT_TERMINAL_PROMPT=0 keeps a missing credential from
# turning into an interactive prompt that would hang a gate.
# ---------------------------------------------------------------------------
function Invoke-HolothecaGit {
    param([Parameter(Mandatory = $true)][string]$RepoPath, [string[]]$Arguments = @())
    $previous = $env:GIT_TERMINAL_PROMPT
    $env:GIT_TERMINAL_PROMPT = '0'
    try {
        $raw = & git -C $RepoPath @Arguments 2>&1
        $code = $LASTEXITCODE
    }
    finally {
        if ($null -eq $previous) { Remove-Item Env:\GIT_TERMINAL_PROMPT -ErrorAction SilentlyContinue }
        else { $env:GIT_TERMINAL_PROMPT = $previous }
    }
    $lines = @()
    foreach ($item in @($raw)) {
        if ($null -ne $item) { $lines += ("{0}" -f $item) }
    }
    return [ordered]@{ code = $code; lines = $lines; text = ($lines -join "`n") }
}

function Get-HolothecaRepoState {
    param([Parameter(Mandatory = $true)][string]$Path)
    $state = [ordered]@{
        path        = $Path
        exists      = $false
        is_repo     = $false
        head        = ''
        tree_clean  = $false
        dirty_paths = @()
        error       = ''
    }
    if (-not (Test-Path -LiteralPath $Path)) {
        $state.error = 'path missing'
        return $state
    }
    $state.exists = $true
    $probe = Invoke-HolothecaGit -RepoPath $Path -Arguments @('rev-parse', '--is-inside-work-tree')
    if ($probe.code -ne 0) {
        $state.error = 'not a git checkout'
        return $state
    }
    $state.is_repo = $true
    $head = Invoke-HolothecaGit -RepoPath $Path -Arguments @('rev-parse', 'HEAD')
    if ($head.code -eq 0 -and $head.lines.Count -gt 0) {
        $state.head = ($head.lines[0]).Trim()
    }
    $status = Invoke-HolothecaGit -RepoPath $Path -Arguments @('status', '--porcelain')
    $paths = @()
    foreach ($line in $status.lines) {
        $trimmed = $line.TrimEnd()
        if ($trimmed.Length -gt 0) { $paths += $trimmed }
    }
    $state.dirty_paths = $paths
    $state.tree_clean = ($paths.Count -eq 0)
    return $state
}

function Resolve-HolothecaRef {
    # Resolves any ref or abbreviated SHA to a full commit id, or '' if the
    # object is not present in this checkout.
    param([Parameter(Mandatory = $true)][string]$RepoPath, [string]$Ref = '')
    if ([string]::IsNullOrWhiteSpace($Ref)) { return '' }
    $probe = Invoke-HolothecaGit -RepoPath $RepoPath -Arguments @('rev-parse', '--verify', '--quiet', ($Ref + '^{commit}'))
    if ($probe.code -ne 0 -or $probe.lines.Count -eq 0) { return '' }
    return ($probe.lines[0]).Trim()
}

function Resolve-HolothecaTag {
    param([Parameter(Mandatory = $true)][string]$RepoPath, [Parameter(Mandatory = $true)][string]$Tag)
    $result = [ordered]@{ exists = $false; object = ''; commit = '' }
    $probe = Invoke-HolothecaGit -RepoPath $RepoPath -Arguments @('rev-parse', '--verify', '--quiet', ('refs/tags/' + $Tag))
    if ($probe.code -ne 0 -or $probe.lines.Count -eq 0) { return $result }
    $result.exists = $true
    $result.object = ($probe.lines[0]).Trim()
    $peel = Invoke-HolothecaGit -RepoPath $RepoPath -Arguments @('rev-parse', '--verify', '--quiet', (('refs/tags/' + $Tag) + '^{commit}'))
    if ($peel.code -eq 0 -and $peel.lines.Count -gt 0) {
        $result.commit = ($peel.lines[0]).Trim()
    }
    return $result
}

function Get-HolothecaRemoteTag {
    # Distinguishes "the remote does not have this tag" from "we could not ask".
    param([Parameter(Mandatory = $true)][string]$RepoPath, [Parameter(Mandatory = $true)][string]$Tag, [switch]$NoRemote)
    $result = [ordered]@{
        state  = 'not-probed'
        remote = ''
        ref    = ('refs/tags/' + $Tag)
        object = ''
        detail = ''
    }
    $remotes = @()
    $list = Invoke-HolothecaGit -RepoPath $RepoPath -Arguments @('remote')
    foreach ($line in $list.lines) {
        $name = $line.Trim()
        if ($name.Length -gt 0) { $remotes += $name }
    }
    if ($remotes.Count -eq 0) {
        $result.state = 'no-remote'
        $result.detail = 'no remote is configured, so absence is a local fact only'
        return $result
    }
    if ($NoRemote) {
        $result.state = 'not-probed'
        $result.detail = 'remote probing disabled by -NoRemote'
        return $result
    }
    $remote = $remotes[0]
    if ($remotes -contains 'origin') { $remote = 'origin' }
    $result.remote = $remote
    $probe = Invoke-HolothecaGit -RepoPath $RepoPath -Arguments @('-c', 'credential.helper=', 'ls-remote', '--tags', '--refs', $remote, $result.ref)
    if ($probe.code -ne 0) {
        $result.state = 'error'
        $detail = $probe.text.Trim()
        if ($detail.Length -gt 200) { $detail = $detail.Substring(0, 200) }
        $result.detail = ('remote query failed: ' + $detail)
        return $result
    }
    foreach ($line in $probe.lines) {
        $trimmed = $line.Trim()
        if ($trimmed.Length -eq 0) { continue }
        $parts = @($trimmed -split '\s+')
        if ($parts.Count -ge 2 -and $parts[1] -eq $result.ref) {
            $result.state = 'found'
            $result.object = $parts[0]
            return $result
        }
    }
    $result.state = 'absent'
    $result.detail = ('remote {0} advertises no {1}' -f $remote, $result.ref)
    return $result
}

function Test-HolothecaTagPoint {
    # The three outcomes R3 requires: the tag is absent locally and the remote
    # does not have it either (local-missing), the remote has it but the local
    # clone does not (not-fetched), or the tag resolves to another commit
    # (mismatch). 'ok' is the fourth, passing outcome.
    param(
        [Parameter(Mandatory = $true)][string]$RepoPath,
        [Parameter(Mandatory = $true)][string]$Tag,
        [Parameter(Mandatory = $true)][string]$ExpectedCommit,
        [switch]$NoRemote
    )
    $result = [ordered]@{
        tag                = $Tag
        expected_commit    = $ExpectedCommit
        actual_commit      = ''
        actual_short       = ''
        expected_short     = (Get-HolothecaShort $ExpectedCommit)
        status             = 'unverified'
        detail             = ''
        remote_state       = ''
        remote_object      = ''
        remote             = ''
        remediation        = ''
        annotated_tag      = $false
    }

    $state = Get-HolothecaRepoState -Path $RepoPath
    if (-not $state.exists) {
        $result.status = 'unverified'
        $result.detail = 'checkout missing: cannot resolve the tag'
        return $result
    }
    if (-not $state.is_repo) {
        $result.status = 'unverified'
        $result.detail = 'not a git checkout: cannot resolve the tag'
        return $result
    }

    $local = Resolve-HolothecaTag -RepoPath $RepoPath -Tag $Tag
    if ($local.exists) {
        $result.actual_commit = $local.commit
        $result.actual_short = Get-HolothecaShort $local.commit
        $result.annotated_tag = ($local.object -ne $local.commit)
        if ($local.commit -eq '') {
            $result.status = 'unverified'
            $result.detail = ('tag {0} exists but does not peel to a commit' -f $Tag)
            return $result
        }
        if ($local.commit -eq $ExpectedCommit) {
            $result.status = 'ok'
            $kind = 'lightweight'
            if ($result.annotated_tag) { $kind = 'annotated' }
            $result.detail = ('tag {0} -> {1} ({2} tag)' -f $Tag, $result.actual_short, $kind)
            return $result
        }
        $result.status = 'mismatch'
        $result.detail = ('tag {0} resolves to {1}, expected {2}' -f $Tag, $result.actual_short, $result.expected_short)
        $result.remediation = 'move the tag deliberately or fix the pin; the gate never moves a tag'
        return $result
    }

    $remote = Get-HolothecaRemoteTag -RepoPath $RepoPath -Tag $Tag -NoRemote:$NoRemote
    $result.remote_state = $remote.state
    $result.remote_object = $remote.object
    $result.remote = $remote.remote

    if ($remote.state -eq 'found') {
        $result.status = 'not-fetched'
        $result.detail = ('tag {0} is absent locally but remote {1} advertises {2} ({3})' -f `
                $Tag, $remote.remote, (Get-HolothecaShort $remote.object), $remote.ref)
        $result.remediation = ('git fetch {0} {1}:{1}' -f $remote.remote, $remote.ref)
        return $result
    }

    $result.status = 'local-missing'
    switch ($remote.state) {
        'no-remote' { $result.detail = ('tag {0} is absent locally and {1}' -f $Tag, $remote.detail) }
        'absent' { $result.detail = ('tag {0} is absent locally; {1}' -f $Tag, $remote.detail) }
        'not-probed' { $result.detail = ('tag {0} is absent locally; remote state unknown ({1})' -f $Tag, $remote.detail) }
        'error' { $result.detail = ('tag {0} is absent locally; remote state unknown ({1})' -f $Tag, $remote.detail) }
        default { $result.detail = ('tag {0} is absent locally' -f $Tag) }
    }
    $result.remediation = ('create the tag at the pinned commit: git -C <repo> tag {0} {1}' -f $Tag, $ExpectedCommit)
    return $result
}

# ---------------------------------------------------------------------------
# Toolchain: recorded only when actually executed; otherwise unverified.
# ---------------------------------------------------------------------------
function Find-HolothecaZig {
    param([string]$ZigPath = '', [string]$ExpectedVersion = '')
    $candidates = @()
    if (-not [string]::IsNullOrWhiteSpace($ZigPath)) { $candidates += $ZigPath }
    $onPath = Get-Command zig -ErrorAction SilentlyContinue
    if ($onPath) { $candidates += $onPath.Source }
    if (-not [string]::IsNullOrWhiteSpace($ExpectedVersion)) {
        $candidates += (Join-Path $env:USERPROFILE ('.zvm\' + $ExpectedVersion + '\zig.exe'))
    }
    foreach ($candidate in $candidates) {
        if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
        if (-not (Test-Path -LiteralPath $candidate)) { continue }
        return (Resolve-Path -LiteralPath $candidate).Path
    }
    return ''
}

function Get-HolothecaToolchain {
    param([string]$ExpectedZig = '', [string]$ZigPath = '')
    $tc = [ordered]@{}

    $zigExe = Find-HolothecaZig -ZigPath $ZigPath -ExpectedVersion $ExpectedZig
    $zig = [ordered]@{
        status   = 'unverified'
        version  = ''
        expected = $ExpectedZig
        path     = $zigExe
        detail   = ''
    }
    if ($zigExe -eq '') {
        $zig.detail = 'zig not found (checked -ZigPath, PATH, %USERPROFILE%\.zvm\<expected>\zig.exe)'
    }
    else {
        $raw = & $zigExe version 2>&1
        if ($LASTEXITCODE -ne 0) {
            $zig.detail = ('zig at {0} did not answer "version"' -f $zigExe)
        }
        else {
            $zig.version = ("{0}" -f (@($raw)[0])).Trim()
            if ([string]::IsNullOrWhiteSpace($ExpectedZig)) {
                $zig.status = 'verified'
                $zig.detail = 'zig version captured; no expected version declared'
            }
            elseif ($zig.version -eq $ExpectedZig) {
                $zig.status = 'verified'
                $zig.detail = ('matches repos.yaml zig {0}' -f $ExpectedZig)
            }
            else {
                $zig.status = 'mismatch'
                $zig.detail = ('repos.yaml declares zig {0}, found {1}' -f $ExpectedZig, $zig.version)
            }
        }
    }
    $tc.zig = $zig

    $ps = [ordered]@{
        status  = 'verified'
        version = $PSVersionTable.PSVersion.ToString()
        edition = ''
        shell   = ''
        detail  = 'read from $PSVersionTable of the process running this script'
    }
    if ($null -ne $PSVersionTable.PSEdition) { $ps.edition = [string]$PSVersionTable.PSEdition }
    if ([string]::IsNullOrEmpty($ps.edition)) { $ps.edition = 'Desktop' }
    $ps.shell = (Join-Path $PSHOME 'powershell.exe')
    if ($ps.edition -eq 'Core') { $ps.shell = (Join-Path $PSHOME 'pwsh.exe') }
    $tc.powershell = $ps

    $os = [ordered]@{
        status  = 'unverified'
        caption = ''
        version = ''
        build   = ''
        arch    = ''
        detail  = ''
    }
    try {
        $os.arch = [string][System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture
    }
    catch {
        $os.arch = [string]$env:PROCESSOR_ARCHITECTURE
    }
    $os.version = [string][System.Environment]::OSVersion.VersionString
    try {
        $wmi = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        $os.caption = [string]$wmi.Caption
        $os.build = [string]$wmi.BuildNumber
        if ([string]::IsNullOrEmpty($os.version)) { $os.version = [string]$wmi.Version }
        $os.status = 'verified'
        $os.detail = 'Get-CimInstance Win32_OperatingSystem'
    }
    catch {
        $os.status = 'unverified'
        $os.detail = ('Win32_OperatingSystem unavailable: {0}' -f $_.Exception.Message)
    }
    $tc.os = $os

    $git = [ordered]@{ status = 'unverified'; version = ''; path = ''; detail = '' }
    $gitCmd = Get-Command git -ErrorAction SilentlyContinue
    if ($gitCmd) {
        $raw = & git --version 2>&1
        if ($LASTEXITCODE -eq 0 -and @($raw).Count -gt 0) {
            $git.version = ("{0}" -f (@($raw)[0])).Trim()
            $git.path = $gitCmd.Source
            $git.status = 'verified'
            $git.detail = 'git --version'
        }
        else {
            $git.detail = 'git --version failed'
        }
    }
    else {
        $git.detail = 'git not found on PATH'
    }
    $tc.git = $git

    return $tc
}

# ---------------------------------------------------------------------------
# dev (holotheca-dev) commit: self-reference is the trap. A manifest written
# inside the repository it describes cannot name a tree that still exists.
# ---------------------------------------------------------------------------
function Get-HolothecaDevCommit {
    param(
        [Parameter(Mandatory = $true)][string]$Workspace,
        [string]$Kind = 'development-snapshot',
        [string]$DevCommitOverride = '',
        [string]$ManifestPath = ''
    )
    $devPath = Join-Path (Join-Path $Workspace 'repos') 'holotheca-dev'
    $result = [ordered]@{
        repo                 = 'holotheca-dev'
        path                 = 'repos/holotheca-dev'
        value                = ''
        value_is_blank       = $true
        status               = 'unverified'
        head                 = ''
        tree_clean           = $false
        dirty_paths          = @()
        declared_outside     = $false
        blank_allowed        = ($Kind -eq 'development-snapshot')
        self_reference_risk  = $false
        detail               = ''
    }

    if (-not [string]::IsNullOrWhiteSpace($ManifestPath)) {
        $devFull = [System.IO.Path]::GetFullPath($devPath)
        $manFull = [System.IO.Path]::GetFullPath($ManifestPath)
        if ($manFull.StartsWith($devFull, [System.StringComparison]::OrdinalIgnoreCase)) {
            $result.self_reference_risk = $true
        }
    }

    $state = Get-HolothecaRepoState -Path $devPath
    if (-not $state.is_repo) {
        $result.detail = 'holotheca-dev is not a git checkout'
        if ($result.blank_allowed) {
            $result.detail = $result.detail + '; a development snapshot may record a blank dev commit'
        }
        return $result
    }
    $result.head = $state.head
    $result.tree_clean = $state.tree_clean
    $result.dirty_paths = $state.dirty_paths

    $value = ''
    if (-not [string]::IsNullOrWhiteSpace($DevCommitOverride)) {
        $value = $DevCommitOverride.Trim()
        $result.declared_outside = $true
    }
    else {
        $value = $state.head
    }
    $result.value = $value
    $result.value_is_blank = [string]::IsNullOrWhiteSpace($value)

    if ($result.value_is_blank) {
        $result.detail = 'no dev commit recorded'
        return $result
    }

    $resolved = Resolve-HolothecaRef -RepoPath $devPath -Ref $value
    if ($resolved -eq '') {
        $result.status = 'unverified'
        $result.detail = 'commit is not present in the local holotheca-dev checkout'
        return $result
    }
    $matchesHead = ($resolved -eq $state.head)
    if ($result.declared_outside -and -not $matchesHead) {
        $result.status = 'unverified'
        $result.detail = ('declared commit {0} exists but the local HEAD is {1}; recorded as declared, not verified' -f (Get-HolothecaShort $resolved), (Get-HolothecaShort $state.head))
        return $result
    }
    if (-not $state.tree_clean) {
        $result.status = 'unverified'
        $result.detail = ('HEAD {0} is recorded, but {1} uncommitted path(s) mean the commit alone does not identify the built tree' -f (Get-HolothecaShort $resolved), $state.dirty_paths.Count)
        return $result
    }
    $result.status = 'verified'
    $result.detail = ('HEAD {0}, working tree clean' -f (Get-HolothecaShort $resolved))
    if ($result.self_reference_risk) {
        $result.status = 'unverified'
        $result.detail = $result.detail + '; manifest written inside repos/holotheca-dev, so the recorded tree is changed by writing this file'
    }
    return $result
}

# ---------------------------------------------------------------------------
# Evidence logs: a log is attestation, never proof. The gate records the file
# digest and the exact line it accepted, and the manifest says so.
# ---------------------------------------------------------------------------
<#
  Digest of everything that defines THIS candidate: kind, tag labels, the full
  pin set, the toolchain, the build parameters and the deliverable digests.
  Evidence logs quote it, so a passing log from another candidate cannot be
  reused, and editing an artifact changes the digest.
#>
function Get-HolothecaCandidateDigest {
    param([Parameter(Mandatory = $true)]$Manifest)
    function Require-Property($Object, [string]$Name, [string]$What) {
        if ($Object -is [System.Collections.IDictionary]) {
            if (-not $Object.Contains($Name)) {
                throw ("candidate digest: {0} is missing required field '{1}'" -f $What, $Name)
            }
            return $Object[$Name]
        }
        if ($null -eq $Object -or $Object.PSObject.Properties.Match($Name).Count -eq 0) {
            throw ("candidate digest: {0} is missing required field '{1}'" -f $What, $Name)
        }
        return $Object.$Name
    }
    function Require-Text($Value, [string]$What) {
        if ([string]::IsNullOrWhiteSpace([string]$Value)) {
            throw ("candidate digest: {0} is blank" -f $What)
        }
        return [string]$Value
    }
    $parts = New-Object System.Collections.Generic.List[string]
    $kind = Require-Text (Require-Property $Manifest 'manifest_kind' 'manifest') 'manifest_kind'
    $parts.Add('kind=' + $kind)
    $tags = @()
    # tag_scope may be absent: "no declared tags" is a valid, empty scope.
    $tagScope = @()
    if ($Manifest -is [System.Collections.IDictionary]) {
        if ($Manifest.Contains('tag_scope')) { $tagScope = @($Manifest['tag_scope']) }
    }
    elseif ($Manifest.PSObject.Properties.Match('tag_scope').Count -gt 0) {
        $tagScope = @($Manifest.tag_scope)
    }
    foreach ($tag in $tagScope) {
        if ($null -eq $tag) { continue }
        $tagRepo = Require-Text (Require-Property $tag 'repo' 'tag_scope') 'tag_scope.repo'
        $tagName = Require-Text (Require-Property $tag 'tag' 'tag_scope') 'tag_scope.tag'
        $tagExpected = ''
        if ($tag.PSObject.Properties.Match('expected_commit').Count -gt 0) {
            $tagExpected = [string]$tag.expected_commit
        }
        $tags += ('{0}@{1}@{2}' -f $tagRepo, $tagName, $tagExpected)
    }
    $parts.Add('tags=' + (($tags | Sort-Object) -join ','))
    $pins = @()
    foreach ($pin in @(Require-Property $Manifest 'pins' 'manifest')) {
        if ($null -eq $pin) { continue }
        $pinRepo = Require-Text (Require-Property $pin 'repo' 'pin') 'pin.repo'
        # write-candidate.ps1 records 'pin_commit'; reading 'commit' here made
        # every pin invisible to the digest (round-3 audit P1-1).
        $pinCommit = Require-Text (Require-Property $pin 'pin_commit' 'pin') 'pin.pin_commit'
        $pins += ('{0}@{1}' -f $pinRepo, $pinCommit)
    }
    if ($pins.Count -eq 0) {
        throw 'candidate digest: the pin set is empty'
    }
    $parts.Add('pins=' + (($pins | Sort-Object) -join ','))
    $dev = Require-Property $Manifest 'dev_commit' 'manifest'
    $devValue = [string](Require-Property $dev 'value' 'dev_commit')
    if (($kind -eq 'release-candidate' -or $kind -eq 'formal-release') -and
        [string]::IsNullOrWhiteSpace($devValue)) {
        throw ('candidate digest: a {0} needs a dev commit' -f $kind)
    }
    $parts.Add('dev=' + $devValue)
    $toolchain = Require-Property $Manifest 'toolchain' 'manifest'
    $zig = Require-Property $toolchain 'zig' 'toolchain'
    $parts.Add('zig=' + (Require-Text (Require-Property $zig 'version' 'toolchain.zig') 'toolchain.zig.version'))
    $build = Require-Property $Manifest 'build_parameters' 'manifest'
    $buildFields = @('command', 'assembled_by', 'source_of_truth', 'zig_version',
                     'abi', 'target', 'optimize', 'extra_declared', 'status', 'detail')
    $buildValues = @()
    foreach ($field in $buildFields) {
        $value = Require-Property $build $field 'build_parameters'
        if ($field -eq 'extra_declared') {
            $items = @()
            foreach ($item in @($value)) {
                if (-not [string]::IsNullOrWhiteSpace([string]$item)) { $items += [string]$item }
            }
            $buildValues += ($field + '=' + (($items | Sort-Object) -join ','))
        }
        else {
            $buildValues += ($field + '=' + [string]$value)
        }
    }
    if (($kind -eq 'release-candidate' -or $kind -eq 'formal-release') -and
        [string]::IsNullOrWhiteSpace([string]$build.abi)) {
        throw ('candidate digest: a {0} needs the ABI it was built against' -f $kind)
    }
    $parts.Add('build=' + ($buildValues -join '|'))
    $artifacts = @()
    foreach ($deliverable in @(Require-Property $Manifest 'deliverables' 'manifest')) {
        if ($null -eq $deliverable) { continue }
        $path = Require-Text (Require-Property $deliverable 'path' 'deliverable') 'deliverable.path'
        $sha = Require-Text (Require-Property $deliverable 'sha256' 'deliverable') 'deliverable.sha256'
        if ($sha -notmatch '^[0-9a-fA-F]{64}$') {
            throw ('candidate digest: deliverable {0} has no 64-hex sha256' -f $path)
        }
        $artifacts += ($path + ':' + $sha.ToLower())
    }
    if (($kind -eq 'release-candidate' -or $kind -eq 'formal-release') -and
        $artifacts.Count -eq 0) {
        throw ('candidate digest: a {0} needs at least one deliverable' -f $kind)
    }
    $parts.Add('artifacts=' + (($artifacts | Sort-Object) -join ','))
    return (Get-HolothecaStringSha256 -Text ($parts -join "`n"))
}

<#
  Content digest of an artifact. Raw SHA-256 is the delivery identity: it is
  what the manifest records, what gets signed and what check-release re-hashes.

  -Canonical additionally normalizes ONLY named, individually explainable
  build-identity fields, and reports each one in -Detailed output:
    * the PE COFF TimeDateStamp (link wall clock);
    * each IMAGE_DEBUG_DIRECTORY entry TimeDateStamp;
    * for a CodeView RSDS payload, the 16-byte GUID and the PDB path bytes.
  Nothing else is rewritten. A non-PE file (a text lock file, an unknown
  artifact type) is never masked: it is compared by raw bytes only. The previous
  implementation zeroed every 64-hex string and whole debug payloads, which
  could hide a real content change (round-3 audit R4-2/R4-3).
#>
function Get-HolothecaArtifactDigest {
    param([Parameter(Mandatory = $true)][string]$Path, [switch]$Canonical, [switch]$Detailed)
    if (-not $Canonical) {
        $raw = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLower()
        if ($Detailed) {
            return [ordered]@{ sha256 = $raw; normalizations = @(); kind = 'raw' }
        }
        return $raw
    }
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $notes = New-Object System.Collections.Generic.List[string]
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        if ($bytes.Length -lt 0x40 -or $bytes[0] -ne 0x4D -or $bytes[1] -ne 0x5A) {
            # Not a PE image: raw identity only. The caller that needs a
            # structural view of plugins.lock uses Test-HolothecaPluginLock.
            $raw = ((([System.BitConverter]::ToString($sha.ComputeHash($bytes))) -replace '-', '')).ToLower()
            if ($Detailed) {
                return [ordered]@{ sha256 = $raw; normalizations = @(); kind = 'raw' }
            }
            return $raw
        }
        $pe = [System.BitConverter]::ToInt32($bytes, 0x3C)
        if ($pe -le 0 -or ($pe + 24) -ge $bytes.Length) {
            $raw = ((([System.BitConverter]::ToString($sha.ComputeHash($bytes))) -replace '-', '')).ToLower()
            if ($Detailed) {
                return [ordered]@{ sha256 = $raw; normalizations = @('pe.parse_failed'); kind = 'raw' }
            }
            return $raw
        }
        $magic = [System.BitConverter]::ToUInt16($bytes, $pe + 24)
        $opt = $pe + 24
        $dirOffset = if ($magic -eq 0x20B) { $opt + 112 } else { $opt + 96 }
        for ($k = 0; $k -lt 4; $k++) { $bytes[$pe + 8 + $k] = 0 }
        $notes.Add('coff.timestamp')
        $debugRva = [System.BitConverter]::ToUInt32($bytes, $dirOffset + 48)
        $debugSize = [System.BitConverter]::ToUInt32($bytes, $dirOffset + 52)
        if ($debugRva -ne 0 -and $debugSize -gt 0) {
            $sectionCount = [System.BitConverter]::ToUInt16($bytes, $pe + 6)
            $optSize = [System.BitConverter]::ToUInt16($bytes, $pe + 20)
            $sections = $pe + 24 + $optSize
            $debugFile = -1
            for ($s = 0; $s -lt $sectionCount; $s++) {
                $hdr = $sections + 40 * $s
                if ($hdr + 40 -gt $bytes.Length) { break }
                $va = [System.BitConverter]::ToUInt32($bytes, $hdr + 12)
                $rawSize = [System.BitConverter]::ToUInt32($bytes, $hdr + 16)
                $raw = [System.BitConverter]::ToUInt32($bytes, $hdr + 20)
                if ($debugRva -ge $va -and $debugRva -lt ($va + $rawSize)) {
                    $debugFile = [int]($raw + ($debugRva - $va))
                    break
                }
            }
            if ($debugFile -gt 0) {
                $entries = [int]($debugSize / 28)
                for ($e = 0; $e -lt $entries; $e++) {
                    $entry = $debugFile + 28 * $e
                    if ($entry + 28 -gt $bytes.Length) { break }
                    $type = [System.BitConverter]::ToUInt32($bytes, $entry + 12)
                    $dataSize = [System.BitConverter]::ToUInt32($bytes, $entry + 16)
                    $dataPtr = [System.BitConverter]::ToUInt32($bytes, $entry + 24)
                    for ($k = 0; $k -lt 4; $k++) { $bytes[$entry + 4 + $k] = 0 }
                    $notes.Add(('debug[{0}].timestamp' -f $e))
                    # IMAGE_DEBUG_TYPE_CODEVIEW == 2, payload "RSDS" + GUID + age + PDB path.
                    if ($type -eq 2 -and $dataSize -ge 24 -and
                        ($dataPtr + $dataSize) -le $bytes.Length -and
                        $bytes[$dataPtr] -eq 0x52 -and $bytes[$dataPtr + 1] -eq 0x53 -and
                        $bytes[$dataPtr + 2] -eq 0x44 -and $bytes[$dataPtr + 3] -eq 0x53) {
                        for ($k = 0; $k -lt 16; $k++) { $bytes[$dataPtr + 4 + $k] = 0 }
                        $notes.Add(('rsds[{0}].guid' -f $e))
                        for ($k = 24; $k -lt $dataSize; $k++) { $bytes[$dataPtr + $k] = 0 }
                        $notes.Add(('rsds[{0}].pdb_path' -f $e))
                    }
                }
            }
        }
        $canonicalDigest = ((([System.BitConverter]::ToString($sha.ComputeHash($bytes))) -replace '-', '')).ToLower()
        if ($Detailed) {
            return [ordered]@{ sha256 = $canonicalDigest; normalizations = @($notes); kind = 'pe' }
        }
        return $canonicalDigest
    }
    finally { $sha.Dispose() }
}

<#
  Verifies every plugins.lock binding against the actual file next to the lock.
  A lock is a set of claims; this turns each claim into a checked fact (round-3
  audit R4-4). Nothing is normalized here.
#>
function Test-HolothecaPluginLock {
    param([Parameter(Mandatory = $true)][string]$LockPath)
    $result = [ordered]@{
        status  = 'unverified'
        path    = $LockPath
        sha256  = ''
        version = 0
        entries = @()
        detail  = ''
    }
    if (-not (Test-Path -LiteralPath $LockPath)) {
        $result.detail = 'lock file not found'
        return $result
    }
    $result.sha256 = (Get-FileHash -LiteralPath $LockPath -Algorithm SHA256).Hash.ToLower()
    try {
        $doc = (Get-Content -LiteralPath $LockPath -Raw -Encoding UTF8) | ConvertFrom-Json
    }
    catch {
        $result.detail = ('lock file is not valid JSON: {0}' -f $_.Exception.Message)
        return $result
    }
    if ($null -eq $doc -or $doc.PSObject.Properties.Match('plugins').Count -eq 0) {
        $result.detail = 'lock file has no plugins array'
        return $result
    }
    $result.version = [int]$doc.version
    $lockDir = Split-Path -Parent ([System.IO.Path]::GetFullPath($LockPath))
    $entries = @()
    $bad = @()
    foreach ($plugin in @($doc.plugins)) {
        if ($null -eq $plugin) { continue }
        $id = [string]$plugin.id
        $relative = [string]$plugin.path
        $declared = [string]$plugin.sha256
        $full = Join-Path $lockDir ($relative -replace '/', '\')
        $actual = ''
        $matchesFile = $false
        if (-not (Test-Path -LiteralPath $full)) {
            $bad += ('{0}: missing {1}' -f $id, $relative)
        }
        else {
            $actual = (Get-FileHash -LiteralPath $full -Algorithm SHA256).Hash.ToLower()
            $matchesFile = ($actual -eq $declared.ToLower())
            if (-not $matchesFile) { $bad += ('{0}: digest mismatch' -f $id) }
        }
        $entries += [ordered]@{
            id      = $id
            path    = $relative
            declared = $declared.ToLower()
            actual  = $actual
            match   = $matchesFile
        }
    }
    $result.entries = $entries
    if ($entries.Count -eq 0) {
        $result.detail = 'lock file pins no plugins'
    }
    elseif ($bad.Count -gt 0) {
        $result.status = 'failed'
        $result.detail = ('{0}/{1} bindings match; {2}' -f ($entries.Count - $bad.Count), $entries.Count, ($bad -join '; '))
    }
    else {
        $result.status = 'verified'
        $result.detail = ('{0}/{1} bindings match the actual DLL bytes' -f $entries.Count, $entries.Count)
    }
    return $result
}

<#
  Structure digest of a plugins.lock whose bindings already verified against
  this build's DLLs. Only the sha256 field of each verified binding is omitted;
  ids, paths, version and the plugin count stay in the hash. This is not a
  blanket "mask all hex" rule: an unverified lock is rejected.
#>
function Get-HolothecaPluginLockStructure {
    param([Parameter(Mandatory = $true)][string]$LockPath)
    $checked = Test-HolothecaPluginLock -LockPath $LockPath
    if ($checked.status -ne 'verified') {
        throw ('cannot compare plugins.lock structure: {0}' -f $checked.detail)
    }
    $parts = New-Object System.Collections.Generic.List[string]
    $parts.Add('version=' + [string]$checked.version)
    foreach ($entry in $checked.entries) {
        $parts.Add(('{0}@{1}@binding-verified' -f $entry.id, $entry.path))
    }
    return (Get-HolothecaStringSha256 -Text (($parts | Sort-Object) -join "`n"))
}

function Test-HolothecaEvidenceLog {
    param(
        [string]$Path = '',
        [string[]]$ExpectedLastLine = @(),
        # Evidence must name the candidate it was produced for. A log without
        # the line, or with another candidate's digest, stays unverified: a
        # passing last line alone cannot bind a run to this batch.
        [string]$ExpectedCandidateDigest = ''
    )
    $result = [ordered]@{
        status     = 'unverified'
        path       = $Path
        sha256     = ''
        bytes      = 0
        last_line  = ''
        expected   = ($ExpectedLastLine -join ' | ')
        candidate_digest = ''
        detail     = ''
    }
    if ([string]::IsNullOrWhiteSpace($Path)) {
        $result.detail = 'no evidence log supplied'
        return $result
    }
    if (-not (Test-Path -LiteralPath $Path)) {
        $result.detail = 'evidence log not found'
        return $result
    }
    $item = Get-Item -LiteralPath $Path
    $result.bytes = $item.Length
    $result.sha256 = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLower()
    $lines = @()
    foreach ($line in (Get-Content -LiteralPath $Path -Encoding UTF8)) {
        if ($line.Trim().Length -gt 0) { $lines += $line.Trim() }
    }
    if ($lines.Count -eq 0) {
        $result.detail = 'evidence log is empty'
        return $result
    }
    $result.last_line = $lines[$lines.Count - 1]
    $recorded = ''
    foreach ($line in $lines) {
        if ($line -match '^candidate_digest=([0-9a-fA-F]{64})$') {
            $recorded = $Matches[1].ToLower()
        }
    }
    $result.candidate_digest = $recorded
    if (-not [string]::IsNullOrWhiteSpace($ExpectedCandidateDigest)) {
        if ($recorded -eq '') {
            $result.detail = 'evidence log does not name a candidate (no candidate_digest line)'
            return $result
        }
        if ($recorded -ne $ExpectedCandidateDigest.ToLower()) {
            $result.detail = ("evidence log was produced for candidate {0}, not {1}" -f
                $recorded.Substring(0, 12), $ExpectedCandidateDigest.Substring(0, 12))
            return $result
        }
    }
    foreach ($expected in $ExpectedLastLine) {
        if ($result.last_line -eq $expected) {
            $result.status = 'verified'
            $result.detail = ("last non-empty line is '{0}'" -f $expected)
            return $result
        }
    }
    $result.detail = ("last non-empty line is '{0}', expected one of: {1}" -f $result.last_line, ($ExpectedLastLine -join ' | '))
    return $result
}

<#
  Resolved directory identity. A path comparison by string is not enough:
  `x`, `x\`, `x\..\x`, a short 8.3 name, a junction and a case variant can all
  name the same directory. On Windows this asks the kernel for the final path
  and expands the long name; elsewhere it falls back to the canonical full path.
#>
function Get-HolothecaDirectoryIdentity {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    $resolved = $Path
    if (-not [System.IO.Path]::IsPathRooted($resolved)) {
        $resolved = Join-Path (Get-Location).Path $resolved
    }
    try { $resolved = [System.IO.Path]::GetFullPath($resolved) } catch { }
    if (Test-Path -LiteralPath $resolved) {
        if ($env:OS -eq 'Windows_NT') {
            if (-not ('HoloPathIdentity' -as [type])) {
                $code = @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class HoloPathIdentity {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateFileW(string name, uint access, uint share,
        IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern uint GetFinalPathNameByHandleW(IntPtr handle,
        StringBuilder path, uint length, uint flags);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern uint GetLongPathNameW(string shortPath,
        StringBuilder longPath, uint length);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr handle);
    public static string Resolve(string path) {
        IntPtr handle = CreateFileW(path, 0, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero);
        if (handle == new IntPtr(-1)) { return null; }
        try {
            StringBuilder buffer = new StringBuilder(4096);
            uint length = GetFinalPathNameByHandleW(handle, buffer, (uint)buffer.Capacity, 0);
            if (length == 0) { return null; }
            if (length > buffer.Capacity) {
                buffer = new StringBuilder((int)length + 1);
                length = GetFinalPathNameByHandleW(handle, buffer, (uint)buffer.Capacity, 0);
                if (length == 0) { return null; }
            }
            string final = buffer.ToString();
            if (final.StartsWith(@"\\?\")) { final = final.Substring(4); }
            StringBuilder longName = new StringBuilder(4096);
            uint longLength = GetLongPathNameW(final, longName, (uint)longName.Capacity);
            if (longLength > 0 && longLength <= longName.Capacity) { final = longName.ToString(); }
            return final;
        }
        finally { CloseHandle(handle); }
    }
}
'@
                Add-Type -TypeDefinition $code -Language CSharp
            }
            try {
                $final = [HoloPathIdentity]::Resolve($resolved)
                if (-not [string]::IsNullOrWhiteSpace($final)) { $resolved = $final }
            }
            catch { }
        }
    }
    return $resolved.TrimEnd('\', '/').ToLowerInvariant()
}

<#
  A delivery record is one build directory described in the same shape the
  candidate comparator understands: raw SHA-256 (delivery identity), canonical
  SHA-256 (named PE fields only), the list of normalized fields, and for
  plugins.lock the verified binding state plus the structural digest.
#>
function Get-HolothecaDeliveryRecord {
    param(
        [Parameter(Mandatory = $true)][string]$BuildDir,
        [string[]]$Paths = @()
    )
    $record = [ordered]@{}
    $keys = @()
    if ($Paths.Count -gt 0) {
        foreach ($path in $Paths) {
            if (-not [string]::IsNullOrWhiteSpace($path)) {
                $keys += (($path -replace '\\', '/').TrimStart('/'))
            }
        }
    }
    elseif (Test-Path -LiteralPath $BuildDir) {
        $rootFull = [System.IO.Path]::GetFullPath($BuildDir)
        foreach ($file in (Get-ChildItem -LiteralPath $rootFull -Recurse -File | Sort-Object FullName)) {
            $keys += $file.FullName.Substring($rootFull.Length).TrimStart('\', '/').Replace('\', '/')
        }
    }
    foreach ($key in ($keys | Sort-Object -Unique)) {
        $full = Join-Path $BuildDir ($key -replace '/', '\')
        if (-not (Test-Path -LiteralPath $full)) {
            $record[$key] = [ordered]@{
                raw = ''; canonical = 'missing'; kind = 'missing';
                normalizations = @(); bytes = 0; missing = $true
            }
            continue
        }
        $detail = Get-HolothecaArtifactDigest -Path $full -Canonical -Detailed
        $entry = [ordered]@{
            raw            = (Get-FileHash -LiteralPath $full -Algorithm SHA256).Hash.ToLower()
            identity       = 'raw (delivery identity)'
            canonical      = $detail.sha256
            kind           = $detail.kind
            normalizations = @($detail.normalizations)
            bytes          = (Get-Item -LiteralPath $full).Length
            missing        = $false
        }
        if ($key -eq 'plugins.lock') {
            # A text lock changes raw bytes with every build. Verify every
            # binding against this build's DLLs, then compare its structure.
            $lock = Test-HolothecaPluginLock -LockPath $full
            $entry.lock_status = $lock.status
            $entry.lock_plugins = @($lock.entries | ForEach-Object { $_.id + '@' + $_.path })
            if ($lock.status -eq 'verified') {
                $entry.canonical = Get-HolothecaPluginLockStructure -LockPath $full
            }
            else {
                $entry.canonical = 'unverified'
            }
        }
        $record[$key] = $entry
    }
    return $record
}

function Get-HolothecaRecordKeys {
    param($Record)
    if ($null -eq $Record) { return @() }
    if ($Record -is [System.Collections.IDictionary]) {
        return @($Record.Keys)
    }
    return @($Record.PSObject.Properties.Name)
}

function Get-HolothecaRecordEntry {
    param($Record, [string]$Key)
    if ($null -eq $Record) { return $null }
    if ($Record -is [System.Collections.IDictionary]) {
        if ($Record.Contains($Key)) { return $Record[$Key] }
        return $null
    }
    $property = $Record.PSObject.Properties[$Key]
    if ($null -ne $property) { return $property.Value }
    return $null
}

<#
  Compares a candidate's delivery record with a build record. The delivery
  scope is the candidate's declared build paths; extra files in the build tree
  are reported as out-of-scope rather than silently widening or failing the
  delivery. A raw digest difference is acceptable only when the canonical
  digest (the named PE fields) is identical and the normalized fields are
  recorded; a canonical difference is always a failure.
#>
<#
  Structural validation of one delivery record entry. A record is attestation,
  so a missing/negative/mistyped field is a rejection, not an implicit value.
#>
function Test-HolothecaRecordField {
    param($Record, [string]$Name)
    if ($null -eq $Record) { return $false }
    if ($Record -is [System.Collections.IDictionary]) {
        return $Record.Contains($Name)
    }
    return ($Record.PSObject.Properties.Match($Name).Count -gt 0)
}

function Test-HolothecaDeliveryEntry {
    param(
        $Record,
        [string]$Key,
        [string]$Side,
        [System.Collections.Generic.List[string]]$Problems
    )
    $entry = Get-HolothecaRecordEntry $Record $Key
    if ($null -eq $entry) {
        $Problems.Add(('{0} {1}: no entry' -f $Side, $Key))
        return $null
    }
    foreach ($field in 'raw', 'canonical', 'kind', 'bytes', 'missing') {
        if (-not (Test-HolothecaRecordField $entry $field)) {
            $Problems.Add(('{0} {1}: missing field {2}' -f $Side, $Key, $field))
            return $null
        }
    }
    if ([bool]$entry.missing) {
        $Problems.Add(('{0} {1}: record says the file is missing' -f $Side, $Key))
        return $null
    }
    $raw = [string]$entry.raw
    $canonical = [string]$entry.canonical
    $kind = [string]$entry.kind
    if ($raw -notmatch '^[0-9a-fA-F]{64}$') {
        $Problems.Add(('{0} {1}: raw is not one SHA-256 hex string' -f $Side, $Key))
    }
    if ($kind -notin @('pe', 'raw')) {
        $Problems.Add(('{0} {1}: unknown kind "{2}"' -f $Side, $Key, $kind))
    }
    $byteCount = -1
    if (-not [int64]::TryParse([string]$entry.bytes, [ref]$byteCount) -or $byteCount -lt 0) {
        $Problems.Add(('{0} {1}: bytes is not a non-negative integer' -f $Side, $Key))
    }
    if ($Key -eq 'plugins.lock') {
        if (-not (Test-HolothecaRecordField $entry 'lock_status') -or
            [string]$entry.lock_status -ne 'verified') {
            $Problems.Add(('{0} {1}: lock bindings are not verified' -f $Side, $Key))
        }
        if ($canonical -notmatch '^[0-9a-fA-F]{64}$') {
            $Problems.Add(('{0} {1}: structure digest is not a SHA-256 hex string' -f $Side, $Key))
        }
        if (-not (Test-HolothecaRecordField $entry 'lock_plugins')) {
            $Problems.Add(('{0} {1}: no verified plugin list' -f $Side, $Key))
        }
    }
    elseif ($kind -eq 'raw') {
        # A non-PE file has no normalization: its canonical digest is its raw
        # digest. Allowing a raw-only difference here was the round-5 P1 hole.
        if ($canonical -notmatch '^[0-9a-fA-F]{64}$') {
            $Problems.Add(('{0} {1}: canonical is not one SHA-256 hex string' -f $Side, $Key))
        }
        elseif ($raw.ToLower() -ne $canonical.ToLower()) {
            $Problems.Add(('{0} {1}: ordinary file raw differs from canonical' -f $Side, $Key))
        }
    }
    elseif ($kind -eq 'pe') {
        if ($canonical -notmatch '^[0-9a-fA-F]{64}$') {
            $Problems.Add(('{0} {1}: canonical is not one SHA-256 hex string' -f $Side, $Key))
        }
        if (-not (Test-HolothecaRecordField $entry 'normalizations')) {
            $Problems.Add(('{0} {1}: PE record has no normalization list' -f $Side, $Key))
        }
        else {
            foreach ($normalization in @($entry.normalizations)) {
                $name = [string]$normalization
                if ($name -notmatch '^(coff\.timestamp|debug\[[0-9]+\]\.timestamp|rsds\[[0-9]+\]\.(guid|pdb_path))$') {
                    $Problems.Add(('{0} {1}: unapproved normalization "{2}"' -f $Side, $Key, $name))
                }
            }
        }
    }
    return $entry
}

function Compare-HolothecaDeliveryRecord {
    param(
        [Parameter(Mandatory = $true)]$CandidateRecord,
        [Parameter(Mandatory = $true)]$BuildRecord,
        [string[]]$Scope = @()
    )
    $result = [ordered]@{
        status        = 'failed'
        missing       = @()
        different     = @()
        invalid       = @()
        identity_only = @()
        extra         = @()
        compared      = @()
        detail        = ''
    }
    $validation = New-Object System.Collections.Generic.List[string]
    $scopeKeys = @()
    if ($Scope.Count -gt 0) {
        foreach ($path in $Scope) {
            if (-not [string]::IsNullOrWhiteSpace($path)) {
                $scopeKeys += (($path -replace '\\', '/').TrimStart('/'))
            }
        }
        $scopeKeys = @($scopeKeys | Sort-Object -Unique)
    }
    else {
        $scopeKeys = @((Get-HolothecaRecordKeys $CandidateRecord) | Sort-Object)
    }
    foreach ($key in $scopeKeys) {
        $candidate = Test-HolothecaDeliveryEntry $CandidateRecord $key 'candidate' $validation
        $build = Test-HolothecaDeliveryEntry $BuildRecord $key 'build' $validation
        if ($null -eq $candidate -or $null -eq $build) {
            if ($null -eq $build) {
                $result.missing += ('{0} (missing from the build)' -f $key)
            }
            else {
                $result.missing += ('{0} (not in the candidate record)' -f $key)
            }
            continue
        }
        if ([string]$candidate.kind -ne [string]$build.kind) {
            $result.different += ('{0} (kind differs)' -f $key)
            continue
        }
        if ([string]$candidate.canonical -ne [string]$build.canonical) {
            $result.different += ('{0} (canonical content differs)' -f $key)
            continue
        }
        if ([int64]$candidate.bytes -ne [int64]$build.bytes) {
            $result.different += ('{0} (byte count differs)' -f $key)
            continue
        }
        if ($key -eq 'plugins.lock') {
            $candidatePlugins = (@($candidate.lock_plugins) | Sort-Object) -join ','
            $buildPlugins = (@($build.lock_plugins) | Sort-Object) -join ','
            if ($candidatePlugins -ne $buildPlugins) {
                $result.different += ('{0} (verified plugin set differs)' -f $key)
            }
            elseif ([string]$candidate.raw -ne [string]$build.raw) {
                $result.identity_only += $key
            }
        }
        elseif ([string]$candidate.kind -eq 'raw') {
            if ([string]$candidate.raw -ne [string]$build.raw) {
                $result.different += ('{0} (ordinary file raw content differs)' -f $key)
            }
        }
        elseif ([string]$candidate.kind -eq 'pe') {
            if ([string]$candidate.raw -ne [string]$build.raw) {
                $candidateNormalizations = (@($candidate.normalizations) | Sort-Object) -join ','
                $buildNormalizations = (@($build.normalizations) | Sort-Object) -join ','
                if ($candidateNormalizations -eq '' -or
                    $candidateNormalizations -ne $buildNormalizations) {
                    $result.different += ('{0} (raw differs without matching approved normalizations)' -f $key)
                }
                else {
                    $result.identity_only += $key
                }
            }
        }
        $result.compared += $key
    }
    $scopeSet = @{}
    foreach ($key in $scopeKeys) { $scopeSet[$key] = $true }
    foreach ($key in (Get-HolothecaRecordKeys $BuildRecord)) {
        if (-not $scopeSet.ContainsKey($key)) { $result.extra += $key }
    }
    $result.invalid = @($validation)
    if ($result.missing.Count -eq 0 -and $result.different.Count -eq 0 -and
        $result.invalid.Count -eq 0) {
        $result.status = 'verified'
        $result.detail = ('{0} deliverable(s) compared; {1} raw-identical; {2} build-identity-only; {3} out-of-scope file(s) ignored' -f
            $result.compared.Count,
            ($result.compared.Count - $result.identity_only.Count), $result.identity_only.Count,
            $result.extra.Count)
    }
    else {
        $parts = @()
        if ($result.missing.Count -gt 0) { $parts += ('missing: ' + ($result.missing -join ', ')) }
        if ($result.different.Count -gt 0) { $parts += ('different: ' + ($result.different -join ', ')) }
        if ($result.invalid.Count -gt 0) { $parts += ('invalid: ' + ($result.invalid -join '; ')) }
        $result.detail = ($parts -join '; ')
    }
    return $result
}

<#
  Checks that a build record was produced from the same pins, dev commit,
  toolchain and build parameters the candidate declares. Delivery comparison
  alone cannot catch "same two builds, wrong candidate".
#>
function Test-HolothecaBuildContext {
    param([Parameter(Mandatory = $true)]$Manifest, [Parameter(Mandatory = $true)]$Record)
    $result = [ordered]@{ status = 'failed'; problems = @() }
    $candidatePins = @{}
    foreach ($pin in @($Manifest.pins)) {
        if ($null -ne $pin) { $candidatePins[[string]$pin.repo] = [string]$pin.pin_commit }
    }
    $recordPins = $Record.pins
    if ($null -eq $recordPins) {
        $result.problems += 'the build record has no pins'
    }
    else {
        $recordPinMap = @{}
        if ($recordPins -is [System.Collections.IDictionary]) {
            foreach ($name in $recordPins.Keys) { $recordPinMap[[string]$name] = [string]$recordPins[$name] }
        }
        else {
            foreach ($property in $recordPins.PSObject.Properties) { $recordPinMap[[string]$property.Name] = [string]$property.Value }
        }
        foreach ($repo in $candidatePins.Keys) {
            if (-not $recordPinMap.ContainsKey($repo)) {
                $result.problems += ('pin {0} is missing from the build' -f $repo)
            }
            elseif ($recordPinMap[$repo] -ne $candidatePins[$repo]) {
                $result.problems += ('pin {0} is {1}, candidate declares {2}' -f $repo,
                    (Get-HolothecaShort $recordPinMap[$repo]), (Get-HolothecaShort $candidatePins[$repo]))
            }
        }
        foreach ($repo in $recordPinMap.Keys) {
            if (-not $candidatePins.ContainsKey($repo)) {
                $result.problems += ('the build has an extra pin {0}' -f $repo)
            }
        }
    }
    $candidateDev = [string]$Manifest.dev_commit.value
    $recordDev = [string]$Record.dev_commit
    if ([string]::IsNullOrWhiteSpace($recordDev)) {
        $result.problems += 'the build record has no dev commit'
    }
    elseif ($recordDev -ne $candidateDev) {
        $result.problems += ('dev commit is {0}, candidate declares {1}' -f
            (Get-HolothecaShort $recordDev), (Get-HolothecaShort $candidateDev))
    }
    $candidateZig = [string]$Manifest.toolchain.zig.version
    $recordZig = ''
    if ($null -ne $Record.toolchain) { $recordZig = [string]$Record.toolchain.zig }
    if ([string]::IsNullOrWhiteSpace($recordZig)) {
        $result.problems += 'the build record has no toolchain'
    }
    elseif ($recordZig -ne $candidateZig) {
        $result.problems += ('toolchain is zig {0}, candidate declares {1}' -f $recordZig, $candidateZig)
    }
    $recordBuild = $Record.build_parameters
    if ($null -eq $recordBuild) {
        $result.problems += 'the build record has no build parameters'
    }
    else {
        foreach ($field in 'command', 'assembled_by', 'source_of_truth', 'zig_version',
                           'abi', 'target', 'optimize', 'extra_declared') {
            $candidateValue = $Manifest.build_parameters.$field
            $recordValue = $recordBuild.$field
            if ($field -eq 'extra_declared') {
                $candidateValue = (@($candidateValue) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | Sort-Object) -join ','
                $recordValue = (@($recordValue) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | Sort-Object) -join ','
            }
            if ([string]$candidateValue -ne [string]$recordValue) {
                $result.problems += ('build parameter {0} is "{1}", candidate declares "{2}"' -f
                    $field, [string]$recordValue, [string]$candidateValue)
            }
        }
    }
    if ($result.problems.Count -eq 0) {
        $result.status = 'verified'
    }
    return $result
}

<#
  Independent check of a stored record against the build directory it names.
  A JSON record proves only internal consistency; recomputing from the retained
  files is what proves the recorded digests describe those bytes.
#>
function Test-HolothecaRecordAgainstFiles {
    param([Parameter(Mandatory = $true)]$Record)
    $result = [ordered]@{ status = 'failed'; problems = @(); detail = '' }
    $root = [string]$Record.root
    if ([string]::IsNullOrWhiteSpace($root)) {
        $result.detail = 'the record has no retained build root'
        return $result
    }
    $buildDir = Join-Path $root '.work\build'
    if (-not (Test-Path -LiteralPath $buildDir)) {
        $result.detail = ('the retained build directory is missing: {0}' -f $buildDir)
        return $result
    }
    $keys = @(Get-HolothecaRecordKeys $Record.artifacts)
    if ($keys.Count -eq 0) {
        $result.detail = 'the record lists no artifacts to recompute'
        return $result
    }
    $recomputed = Get-HolothecaDeliveryRecord -BuildDir $buildDir -Paths $keys
    foreach ($key in $keys) {
        $stored = Get-HolothecaRecordEntry $Record.artifacts $key
        $actual = Get-HolothecaRecordEntry $recomputed $key
        if ($null -eq $stored -or $null -eq $actual) {
            $result.problems += ('{0}: the retained file is missing' -f $key)
            continue
        }
        if ([string]$stored.raw -ne [string]$actual.raw) {
            $result.problems += ('{0}: raw digest does not match the retained file' -f $key)
        }
        if ([string]$stored.canonical -ne [string]$actual.canonical) {
            $result.problems += ('{0}: canonical digest does not match the retained file' -f $key)
        }
        if ([string]$stored.bytes -ne [string]$actual.bytes) {
            $result.problems += ('{0}: byte count does not match the retained file' -f $key)
        }
    }
    if ($result.problems.Count -eq 0) {
        $result.status = 'verified'
        $result.detail = ('{0} artifact(s) re-hashed from {1}' -f $keys.Count, $buildDir)
    }
    else {
        $result.detail = ($result.problems -join '; ')
    }
    return $result
}

# ---------------------------------------------------------------------------
# Deliverable attribution: scripts/build.ps1 assembles these exact names.
# Anything not in this table is recorded with producer 'unknown' rather than
# guessed.
# ---------------------------------------------------------------------------
function Get-HolothecaProducer {
    param([string]$RelativePath)
    $map = @{
        'holotheca.exe'    = 'holotheca-cli'
        'paged.dll'        = 'holotheca-driver-paged'
        'text.dll'         = 'holotheca-query-text'
        'extra/dir.dll'    = 'holotheca-driver-dir'
        'extra/table.dll'  = 'holotheca-driver-table'
        'extra/align.dll'  = 'holotheca-query-align'
        'plugins.lock'     = 'holotheca-dev'
    }
    if ($map.ContainsKey($RelativePath)) { return $map[$RelativePath] }
    return 'unknown'
}

function Get-HolothecaFileRole {
    param([string]$Name)
    if ($Name.EndsWith('.sig')) { return 'signature' }
    if ($Name -eq 'plugins.lock') { return 'lock' }
    if ($Name.EndsWith('.dll') -or $Name.EndsWith('.exe')) { return 'binary' }
    return 'other'
}

function Get-HolothecaBuildParameters {
    param([string]$ZigVersion = '', [string]$Abi = '', [string[]]$Extra = @())
    $extraList = @()
    foreach ($item in $Extra) {
        if (-not [string]::IsNullOrWhiteSpace($item)) { $extraList += $item.Trim() }
    }
    return [ordered]@{
        command        = 'zig build'
        assembled_by   = 'repos/holotheca-dev/scripts/build.ps1'
        source_of_truth = 'scripts/build.ps1 invokes "zig build" per repository with no -D flags; optimize and target are each build.zig default'
        zig_version    = $ZigVersion
        abi            = $Abi
        target         = 'host native (build.zig default)'
        optimize       = 'repo default (standardOptimizeOption, no -Doptimize passed)'
        extra_declared = $extraList
        status         = 'declared'
        detail         = 'Recorded from scripts/build.ps1; not re-derived from the artifacts themselves.'
    }
}
