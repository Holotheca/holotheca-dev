# SPDX-License-Identifier: Apache-2.0
# R3 evidence harness: throwaway git repositories under %TEMP% prove that
# scripts/check-release.ps1 reports every tag outcome correctly, in both
# directions (positive and negative).
#
# It never touches the real workspace: everything happens under
# %TEMP%\holotheca-r3-<guid>, which is removed at the end. It creates no tag in
# any real repository, pushes nowhere, and writes no file outside the temp tree.
#
# What it proves:
#   * all tags at the pinned commits          -> PASS, exit 0
#   * a deleted tag, no remote                -> "MISSING" (local-missing), exit 1 for a formal release
#   * a deleted tag, remote still has it      -> "NOT-FETCHED", exit 1 for a formal release, with a fetch hint
#   * a moved tag                             -> "MISMATCH", exit 1 for a formal release
#   * the same missing tag in a candidate     -> reported but NOT required: exit 0
#   * a formal release with skipped cold/sign -> INCOMPLETE, exit 2, both listed as UNVERIFIED
#   * a formal release with recorded evidence -> PASS, exit 0
#   * pin drift and artifact digest mismatch  -> FAIL, exit 1
#   * a missing manifest                      -> usage error, exit 3
#
# The cold-start and signing "evidence" logs used here are synthetic fixtures:
# they exercise the classification logic, they are not proof of a cold build.
#
# Runs under both shells:
#   powershell.exe -NoProfile -File scripts/test-release-gate.ps1
#   pwsh -NoProfile -File scripts/test-release-gate.ps1 -ShowOutput
#
# ASCII only: Windows PowerShell 5.1 decodes a BOM-less .ps1 as ANSI.
param([switch]$Keep, [switch]$ShowOutput)

$ErrorActionPreference = 'Stop'

$scriptDir = $PSScriptRoot
$checkRelease = Join-Path $scriptDir 'check-release.ps1'
$writeCandidate = Join-Path $scriptDir 'write-candidate.ps1'

if (-not (Test-Path -LiteralPath $checkRelease)) { throw "missing $checkRelease" }
if (-not (Test-Path -LiteralPath $writeCandidate)) { throw "missing $writeCandidate" }
# The digest assertions in case 18 call the same function the gate uses.
. (Join-Path $scriptDir 'release-common.ps1')

# Re-invoke the scripts under the same shell that runs this harness, so both
# shells exercise the gates and exit codes are observable.
$shellExe = Join-Path $PSHOME 'powershell.exe'
if ($null -ne $PSVersionTable.PSEdition -and $PSVersionTable.PSEdition -eq 'Core') {
    $shellExe = Join-Path $PSHOME 'pwsh.exe'
}
if (-not (Test-Path -LiteralPath $shellExe)) {
    try { $shellExe = (Get-Process -Id $PID).Path } catch { }
}
if (-not (Test-Path -LiteralPath $shellExe)) { throw 'cannot locate the shell executable to re-invoke scripts with' }

$script:passCount = 0
$script:failCount = 0

# Native stderr must not become a terminating error: git prints harmless
# warnings (line endings, for example) and PowerShell 5.1 turns redirected
# native stderr into ErrorRecords. Failures are detected from exit codes.
function Invoke-Native {
    param([Parameter(Mandatory = $true)][string]$Exe, [string[]]$Arguments = @())
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $raw = & $Exe @Arguments 2>&1
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previous
    }
    return [ordered]@{ code = $code; lines = @($raw) }
}

function Assert-That {
    param([string]$Label, [bool]$Condition, [string]$Detail = '')
    if ($Condition) {
        $script:passCount++
        Write-Host ('PASS {0}' -f $Label)
    }
    else {
        $script:failCount++
        Write-Host ('FAIL {0} :: {1}' -f $Label, $Detail)
    }
}

function Invoke-Script {
    param([Parameter(Mandatory = $true)][string]$ScriptPath, [string[]]$Arguments = @())
    $all = @('-NoProfile', '-File', $ScriptPath) + $Arguments
    $result = Invoke-Native -Exe $shellExe -Arguments $all
    $text = (@($result.lines) | Out-String)
    return [ordered]@{ code = $result.code; text = $text }
}

function Invoke-Git {
    param([Parameter(Mandatory = $true)][string]$Path, [string[]]$Arguments = @())
    $all = @('-C', $Path) + $Arguments
    $result = Invoke-Native -Exe 'git' -Arguments $all
    $text = (@($result.lines) -join "`n")
    if ($result.code -ne 0) {
        throw ('git {0} failed in {1} (exit {2}): {3}' -f ($Arguments -join ' '), $Path, $result.code, $text)
    }
    return $text
}

function New-TestRepo {
    param([Parameter(Mandatory = $true)][string]$Path)
    New-Item -ItemType Directory -Force -Path $Path | Out-Null
    Invoke-Git -Path $Path -Arguments @('init', '-q') | Out-Null
    Invoke-Git -Path $Path -Arguments @('config', 'user.name', 'release-gate-test') | Out-Null
    Invoke-Git -Path $Path -Arguments @('config', 'user.email', 'release-gate@example.invalid') | Out-Null
    Invoke-Git -Path $Path -Arguments @('config', 'commit.gpgsign', 'false') | Out-Null
    Invoke-Git -Path $Path -Arguments @('config', 'core.autocrlf', 'false') | Out-Null
    Invoke-Git -Path $Path -Arguments @('config', 'core.safecrlf', 'false') | Out-Null
}

function Add-TestCommit {
    param([string]$Path, [string]$File, [string]$Content, [string]$Message)
    $full = Join-Path $Path $File
    [System.IO.File]::WriteAllText($full, ($Content + "`n"), (New-Object System.Text.UTF8Encoding($false)))
    Invoke-Git -Path $Path -Arguments @('add', '--', $File) | Out-Null
    Invoke-Git -Path $Path -Arguments @('commit', '-q', '-m', $Message) | Out-Null
    return (Invoke-Git -Path $Path -Arguments @('rev-parse', 'HEAD')).Trim()
}

function Write-TextFile {
    param([string]$Path, [string]$Text)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}

$temp = Join-Path ([System.IO.Path]::GetTempPath()) ('holotheca-r3-' + [guid]::NewGuid().ToString('N'))
$ws = Join-Path $temp 'ws'
$repos = Join-Path $ws 'repos'
$build = Join-Path $ws '.work\build'
$coldLog = Join-Path $temp 'cold-evidence.log'
$coldLog2 = Join-Path $temp 'cold-evidence-2.log'
$coldRecord1 = Join-Path $temp 'cold-record-1.json'
$coldRecord2 = Join-Path $temp 'cold-record-2.json'
$signLog = Join-Path $temp 'sign-evidence.log'

$passShell = 'unknown'
try { $passShell = ([string]$PSVersionTable.PSVersion) } catch { }

Write-Host '== release gate evidence harness (R3) =='
Write-Host ('  shell    {0} (PowerShell {1}, {2})' -f $shellExe, $passShell, $PSVersionTable.PSEdition)
Write-Host ('  temp     {0}' -f $temp)
Write-Host ''

try {
    New-Item -ItemType Directory -Force -Path $repos | Out-Null

    # --- three pinned repositories -----------------------------------------
    $spec = Join-Path $repos 'holotheca-spec'
    $cli = Join-Path $repos 'holotheca-cli'
    $core = Join-Path $repos 'holotheca-core'
    foreach ($dir in @($spec, $cli, $core)) { New-TestRepo -Path $dir }

    $specC1 = Add-TestCommit -Path $spec -File 'a.txt' -Content 'spec one' -Message 'c1'
    $specC2 = Add-TestCommit -Path $spec -File 'b.txt' -Content 'spec two' -Message 'c2'
    $cliC1 = Add-TestCommit -Path $cli -File 'a.txt' -Content 'cli one' -Message 'c1'
    $cliC2 = Add-TestCommit -Path $cli -File 'b.txt' -Content 'cli two' -Message 'c2'
    $coreC1 = Add-TestCommit -Path $core -File 'a.txt' -Content 'core one' -Message 'c1'
    $coreC2 = Add-TestCommit -Path $core -File 'b.txt' -Content 'core two' -Message 'c2'

    # The happy state: v0.1.0 sits on the pin (HEAD) of every repository.
    foreach ($dir in @($spec, $cli, $core)) {
        Invoke-Git -Path $dir -Arguments @('tag', 'v0.1.0') | Out-Null
    }

    # Only holotheca-cli gets a remote, so "remote has it, local does not" can
    # be distinguished from "nobody has it".
    $bareRemote = Join-Path $temp 'remote-cli.git'
    New-Item -ItemType Directory -Force -Path $bareRemote | Out-Null
    Invoke-Git -Path $bareRemote -Arguments @('init', '--bare', '-q') | Out-Null
    Invoke-Git -Path $cli -Arguments @('remote', 'add', 'origin', $bareRemote) | Out-Null
    Invoke-Git -Path $cli -Arguments @('push', '-q', 'origin', '--all') | Out-Null
    Invoke-Git -Path $cli -Arguments @('push', '-q', 'origin', '--tags') | Out-Null

    # --- dev repository with repos.yaml ------------------------------------
    $dev = Join-Path $repos 'holotheca-dev'
    New-TestRepo -Path $dev
    $yaml = @(
        '# R3 harness fixture, not the real pin file.',
        'version: 0.1.0',
        'state: tagged',
        'zig: 0.17.1',
        'abi: 3',
        'updated: 2026-12-13',
        '',
        'repos:',
        '  holotheca-spec:',
        '    kind: contract',
        ('    commit: ' + $specC2),
        '  holotheca-cli:',
        '    kind: executable',
        ('    commit: ' + $cliC2),
        '  holotheca-core:',
        '    kind: c-library',
        ('    commit: ' + $coreC2)
    ) -join "`n"
    Write-TextFile -Path (Join-Path $dev 'repos.yaml') -Text ($yaml + "`n")
    Invoke-Git -Path $dev -Arguments @('add', '--', 'repos.yaml') | Out-Null
    Invoke-Git -Path $dev -Arguments @('commit', '-q', '-m', 'harness pins') | Out-Null

    # --- build outputs ------------------------------------------------------
    Write-TextFile -Path (Join-Path $build 'app.exe') -Text "harness binary v1`n"
    Write-TextFile -Path (Join-Path $build 'plugin.dll') -Text "harness plugin v1`n"
    $pluginHash = (Get-FileHash -LiteralPath (Join-Path $build 'plugin.dll') -Algorithm SHA256).Hash.ToLower()
    $lockDoc = [ordered]@{
        version = 1
        plugins = @([ordered]@{ id = 'plugin'; path = 'plugin.dll'; sha256 = $pluginHash })
    }
    Write-TextFile -Path (Join-Path $build 'plugins.lock') -Text (($lockDoc | ConvertTo-Json -Depth 5) + "`n")

    # --- synthetic evidence logs (classification fixtures, not proof) ------
    # A log must name the candidate it was produced for, so it is written per
    # manifest from that manifest's frozen digest.
    function Write-Evidence([string]$ManifestPath) {
        $doc = (Get-Content -LiteralPath $ManifestPath -Raw -Encoding UTF8) | ConvertFrom-Json
        $digest = [string]$doc.candidate_digest
        # R4 needs two distinct runs: two logs, two run ids, both with a full
        # gate and a non-empty artifact set.
        foreach ($entry in @(@($coldLog, [guid]::NewGuid().ToString('N')), @($coldLog2, [guid]::NewGuid().ToString('N')))) {
            Write-TextFile -Path $entry[0] -Text ("== cold start (SYNTHETIC FIXTURE)`n" +
                ("candidate_digest={0}`n" -f $digest) +
                ("check-cold: run-id {0}`n" -f $entry[1]) +
                "check-cold: gate full`n" +
                "check-cold: 6 artifact(s) in temp`n" +
                "check-cold: ok`n")
        }
        Write-TextFile -Path $signLog -Text ("== signatures (SYNTHETIC FIXTURE)`n" +
            ("candidate_digest={0}`n" -f $digest) + "sign-release: verified`n")
        $buildPaths = @($doc.deliverables | ForEach-Object { [string]$_.build_path })
        $pinMap = [ordered]@{}
        foreach ($pin in @($doc.pins)) { $pinMap[[string]$pin.repo] = [string]$pin.pin_commit }
        $runRoots = @((Join-Path $temp 'run1-root'), (Join-Path $temp 'run2-root'))
        foreach ($runRoot in $runRoots) {
            $runBuild = Join-Path $runRoot '.work\build'
            New-Item -ItemType Directory -Force -Path $runBuild | Out-Null
            Copy-Item -Path (Join-Path $build '*') -Destination $runBuild -Recurse -Force
        }
        foreach ($entry in @(@($coldRecord1, [guid]::NewGuid().ToString('N'), 'full', $runRoots[0]),
                             @($coldRecord2, [guid]::NewGuid().ToString('N'), 'full', $runRoots[1]))) {
            $runBuild = Join-Path $entry[3] '.work\build'
            $artifacts = Get-HolothecaDeliveryRecord -BuildDir $runBuild -Paths $buildPaths
            $record = [ordered]@{
                run_id           = $entry[1]
                candidate_digest = $digest
                gate             = $entry[2]
                gate_exit        = 0
                recorded_utc     = '2026-12-14T00:00:00Z'
                root             = $entry[3]
                pins             = $pinMap
                dev_commit       = [string]$doc.dev_commit.value
                toolchain        = [ordered]@{ zig = [string]$doc.toolchain.zig.version }
                build_parameters = $doc.build_parameters
                artifacts        = $artifacts
            }
            Write-TextFile -Path $entry[0] -Text ((ConvertTo-Json $record -Depth 12) + "`n")
        }
    }

    function Get-EvidenceExtra {
        return @('-ColdEvidence', $coldLog, '-ColdEvidence2', $coldLog2,
                 '-ColdRecord', $coldRecord1, '-ColdRecord2', $coldRecord2,
                 '-EvidenceDir', (Join-Path $temp 'r4-evidence'),
                 '-SignatureEvidence', $signLog)
    }

    function New-Manifest {
        param([string]$Kind, [string]$Name, [switch]$WithEvidence, [string[]]$Extra = @())
        $out = Join-Path $temp $Name
        $arguments = @('-Workspace', $ws, '-Kind', $Kind, '-Out', $out, '-Tag', 'v0.1.0', '-ExpectPins', '0')
        if ($WithEvidence) { $arguments += (Get-EvidenceExtra) }
        $arguments += $Extra
        $written = Invoke-Script -ScriptPath $writeCandidate -Arguments $arguments
        if ($written.code -ne 0) {
            Write-Host ('  write-candidate FAILED for {0} (exit {1})' -f $Kind, $written.code)
            Write-Host $written.text
        }
        return [ordered]@{ path = $out; code = $written.code; text = $written.text }
    }

    function Invoke-Gate {
        param([string]$ManifestPath, [string[]]$Extra = @())
        $arguments = @('-Workspace', $ws, '-Manifest', $ManifestPath, '-SkipCold')
        $arguments += $Extra
        $result = Invoke-Script -ScriptPath $checkRelease -Arguments $arguments
        $verdict = ''
        foreach ($line in ($result.text -split "`r?`n")) {
            if ($line -match '^check-release:') { $verdict = $line.Trim() }
        }
        Write-Host ('  gate exit={0} :: {1}' -f $result.code, $verdict)
        if ($ShowOutput) { Write-Host $result.text }
        return $result
    }

    function Assert-NoCompletePass {
        param([string]$Label, [string]$Text)
        # Child stdout keeps CRLF line endings, so anchors allow an optional CR.
        Assert-That -Label ($Label + ': no bare "check-release: PASS" line') -Condition (-not ($Text -match '(?m)^check-release: PASS\r?$')) -Detail 'the gate printed a complete pass'
    }

    # -----------------------------------------------------------------------
    # 1. candidate: all tags present, cold and signing skipped
    # -----------------------------------------------------------------------
    Write-Host ''
    Write-Host '-- case 1: release candidate, all tags present, cold/signing skipped --'
    $m1 = New-Manifest -Kind 'release-candidate' -Name 'm1-candidate.json'
    Assert-That -Label 'case 1: manifest written (exit 0)' -Condition ($m1.code -eq 0) -Detail ('exit ' + $m1.code)
    $r = Invoke-Gate -ManifestPath $m1.path
    Assert-That -Label 'case 1: gate exit 0 (a candidate may verify pins only)' -Condition ($r.code -eq 0) -Detail ('exit ' + $r.code)
    Assert-That -Label 'case 1: verdict PASS (PARTIAL)' -Condition ($r.text -match 'release gate: PASS \(PARTIAL\)') -Detail $r.text
    Assert-NoCompletePass -Label 'case 1' -Text $r.text
    Assert-That -Label 'case 1: cold_start reported UNVERIFIED' -Condition ($r.text -match '(?m)^\s+UNVERIFIED\s+cold_start') -Detail $r.text
    Assert-That -Label 'case 1: signing reported UNVERIFIED' -Condition ($r.text -match '(?m)^\s+UNVERIFIED\s+signing') -Detail $r.text
    Assert-That -Label 'case 1: every tag resolves ok' -Condition (([regex]::Matches($r.text, '(?m)^\s+ok\s+holotheca-\S+\s+v0\.1\.0 -> ')).Count -eq 3) -Detail $r.text

    # -----------------------------------------------------------------------
    # 2. formal release without cold/signing evidence -> INCOMPLETE, exit 2
    # -----------------------------------------------------------------------
    Write-Host ''
    Write-Host '-- case 2: formal release, no cold/signing evidence --'
    $m2 = New-Manifest -Kind 'formal-release' -Name 'm2-formal-no-evidence.json'
    $r = Invoke-Gate -ManifestPath $m2.path
    Assert-That -Label 'case 2: gate exit 2 (required check not verified)' -Condition ($r.code -eq 2) -Detail ('exit ' + $r.code)
    Assert-That -Label 'case 2: verdict INCOMPLETE' -Condition ($r.text -match 'release gate: INCOMPLETE') -Detail $r.text
    Assert-That -Label 'case 2: cold_start listed as UNVERIFIED' -Condition ($r.text -match '(?m)^\s+UNVERIFIED\s+cold_start') -Detail $r.text
    Assert-That -Label 'case 2: signing listed as UNVERIFIED' -Condition ($r.text -match '(?m)^\s+UNVERIFIED\s+signing') -Detail $r.text
    Assert-NoCompletePass -Label 'case 2' -Text $r.text

    # -----------------------------------------------------------------------
    # 3. formal release with evidence -> PASS, exit 0
    # -----------------------------------------------------------------------
    Write-Host ''
    Write-Host '-- case 3: formal release with evidence (synthetic logs) --'
    $m3 = New-Manifest -Kind 'formal-release' -Name 'm3-formal-with-evidence.json'
    Write-Evidence $m3.path
    $r = Invoke-Gate -ManifestPath $m3.path -Extra (Get-EvidenceExtra)
    Assert-That -Label 'case 3: gate exit 0' -Condition ($r.code -eq 0) -Detail ('exit ' + $r.code)
    Assert-That -Label 'case 3: verdict PASS' -Condition ($r.text -match 'release gate: PASS \(') -Detail $r.text
    Assert-That -Label 'case 3: bare "check-release: PASS" line' -Condition ($r.text -match '(?m)^check-release: PASS\r?$') -Detail $r.text

    # -----------------------------------------------------------------------
    # 4. tag deleted, no remote -> local-missing, formal exit 1
    # -----------------------------------------------------------------------
    Write-Host ''
    Write-Host '-- case 4: tag deleted locally in a repository without a remote --'
    Invoke-Git -Path $spec -Arguments @('tag', '-d', 'v0.1.0') | Out-Null
    $r = Invoke-Gate -ManifestPath $m3.path -Extra (Get-EvidenceExtra)
    Assert-That -Label 'case 4: gate exit 1 (formal release requires the tag)' -Condition ($r.code -eq 1) -Detail ('exit ' + $r.code)
    Assert-That -Label 'case 4: outcome MISSING (local-missing)' -Condition ($r.text -match '(?m)^\s+MISSING\s+holotheca-spec') -Detail $r.text
    Assert-That -Label 'case 4: detail says absent locally' -Condition ($r.text -match 'absent locally') -Detail $r.text
    Assert-That -Label 'case 4: tag check marked FAILED' -Condition ($r.text -match '(?m)^\s+FAILED\s+tags') -Detail $r.text

    # -----------------------------------------------------------------------
    # 5. same missing tag, candidate kind -> a DECLARED tag must fail
    #    (rework item 17: "undeclared is fine, declared-but-wrong is not")
    # -----------------------------------------------------------------------
    Write-Host ''
    Write-Host '-- case 5: same missing tag in a candidate manifest --'
    $m5 = New-Manifest -Kind 'release-candidate' -Name 'm5-candidate-missing-tag.json'
    $r = Invoke-Gate -ManifestPath $m5.path
    Assert-That -Label 'case 5: gate exit 1 (a declared tag that is missing must fail)' -Condition ($r.code -eq 1) -Detail ('exit ' + $r.code)
    Assert-That -Label 'case 5: missing tag still reported' -Condition ($r.text -match '(?m)^\s+MISSING\s+holotheca-spec') -Detail $r.text
    Assert-That -Label 'case 5: the tags check FAILED' -Condition ($r.text -match '(?m)^\s+FAILED\s+tags') -Detail $r.text
    Assert-NoCompletePass -Label 'case 5' -Text $r.text

    # 5b. a candidate that declares NO tag at all passes: only declarations
    #     are claims that must hold.
    Write-Host ''
    Write-Host '-- case 5b: candidate manifest with no declared tags --'
    $m5bPath = Join-Path (Split-Path -Parent $m5.path) 'm5b-candidate-no-tags.json'
    $doc = (Get-Content -LiteralPath $m5.path -Raw -Encoding UTF8) | ConvertFrom-Json
    $doc.PSObject.Properties.Remove('tag_scope')
    Write-TextFile -Path $m5bPath -Text ((ConvertTo-Json $doc -Depth 20) + "`n")
    $r = Invoke-Gate -ManifestPath $m5bPath
    Assert-That -Label 'case 5b: gate exit 0 (no declaration, nothing to disprove)' -Condition ($r.code -eq 0) -Detail ('exit ' + $r.code)
    Assert-That -Label 'case 5b: tags reported as not-required' -Condition ($r.text -match '(?m)^\s+NOT-REQUIRED\s+tags') -Detail $r.text

    # -----------------------------------------------------------------------
    # 6. tag deleted locally, remote still has it -> not-fetched, formal exit 1
    # -----------------------------------------------------------------------
    Write-Host ''
    Write-Host '-- case 6: tag deleted locally while the remote still advertises it --'
    Invoke-Git -Path $cli -Arguments @('tag', '-d', 'v0.1.0') | Out-Null
    $r = Invoke-Gate -ManifestPath $m3.path -Extra (Get-EvidenceExtra)
    Assert-That -Label 'case 6: gate exit 1' -Condition ($r.code -eq 1) -Detail ('exit ' + $r.code)
    Assert-That -Label 'case 6: outcome NOT-FETCHED' -Condition ($r.text -match '(?m)^\s+NOT-FETCHED\s+holotheca-cli') -Detail $r.text
    Assert-That -Label 'case 6: prints the fetch remediation' -Condition ($r.text -match 'git fetch origin refs/tags/v0\.1\.0') -Detail $r.text

    # -----------------------------------------------------------------------
    # 7. fetch the tag back -> PASS again
    # -----------------------------------------------------------------------
    Write-Host ''
    Write-Host '-- case 7: restore the deleted local tags --'
    Invoke-Git -Path $spec -Arguments @('tag', 'v0.1.0') | Out-Null
    Invoke-Git -Path $cli -Arguments @('fetch', '-q', 'origin', 'refs/tags/v0.1.0:refs/tags/v0.1.0') | Out-Null
    $r = Invoke-Gate -ManifestPath $m3.path -Extra (Get-EvidenceExtra)
    Assert-That -Label 'case 7: gate exit 0 after restoring the tags' -Condition ($r.code -eq 0) -Detail ('exit ' + $r.code)
    Assert-That -Label 'case 7: verdict PASS' -Condition ($r.text -match 'release gate: PASS \(') -Detail $r.text

    # -----------------------------------------------------------------------
    # 8. moved tag -> mismatch, formal exit 1
    # -----------------------------------------------------------------------
    Write-Host ''
    Write-Host '-- case 8: tag moved to a different commit --'
    Invoke-Git -Path $core -Arguments @('tag', '-f', 'v0.1.0', $coreC1) | Out-Null
    $r = Invoke-Gate -ManifestPath $m3.path -Extra (Get-EvidenceExtra)
    Assert-That -Label 'case 8: gate exit 1' -Condition ($r.code -eq 1) -Detail ('exit ' + $r.code)
    Assert-That -Label 'case 8: outcome MISMATCH' -Condition ($r.text -match '(?m)^\s+MISMATCH\s+holotheca-core') -Detail $r.text
    Assert-That -Label 'case 8: names expected and actual commit' -Condition ($r.text -match ('resolves to ' + $coreC1.Substring(0, 12)) -and $r.text -match ('expected ' + $coreC2.Substring(0, 12))) -Detail $r.text
    Invoke-Git -Path $core -Arguments @('tag', '-f', 'v0.1.0', $coreC2) | Out-Null

    # -----------------------------------------------------------------------
    # 9. pin drift -> FAIL, exit 1
    # -----------------------------------------------------------------------
    Write-Host ''
    Write-Host '-- case 9: checkout HEAD drifts from the pinned commit --'
    Invoke-Git -Path $core -Arguments @('reset', '-q', '--hard', $coreC1) | Out-Null
    Invoke-Git -Path $core -Arguments @('tag', '-f', 'v0.1.0', $coreC1) | Out-Null
    $r = Invoke-Gate -ManifestPath $m3.path -Extra (Get-EvidenceExtra)
    Assert-That -Label 'case 9: gate exit 1' -Condition ($r.code -eq 1) -Detail ('exit ' + $r.code)
    Assert-That -Label 'case 9: outcome DRIFT' -Condition ($r.text -match '(?m)^\s+DRIFT\s+holotheca-core') -Detail $r.text
    Invoke-Git -Path $core -Arguments @('reset', '-q', '--hard', $coreC2) | Out-Null
    Invoke-Git -Path $core -Arguments @('tag', '-f', 'v0.1.0', $coreC2) | Out-Null

    # -----------------------------------------------------------------------
    # 10. artifact digest mismatch -> FAIL, exit 1
    # -----------------------------------------------------------------------
    Write-Host ''
    Write-Host '-- case 10: build artifact changed after the manifest was written --'
    $m10 = New-Manifest -Kind 'release-candidate' -Name 'm10-candidate-artifacts.json'
    Write-TextFile -Path (Join-Path $build 'app.exe') -Text "harness binary v2 (tampered)`n"
    $r = Invoke-Gate -ManifestPath $m10.path
    Assert-That -Label 'case 10: gate exit 1' -Condition ($r.code -eq 1) -Detail ('exit ' + $r.code)
    Assert-That -Label 'case 10: artifact digest MISMATCH' -Condition ($r.text -match '(?m)^\s+MISMATCH\s+app\.exe') -Detail $r.text
    Assert-That -Label 'case 10: artifact check FAILED' -Condition ($r.text -match '(?m)^\s+FAILED\s+artifacts') -Detail $r.text
    Write-TextFile -Path (Join-Path $build 'app.exe') -Text "harness binary v1`n"

    # -----------------------------------------------------------------------
    # 11. missing manifest -> usage error, exit 3
    # -----------------------------------------------------------------------
    Write-Host ''
    Write-Host '-- case 11: manifest path does not exist --'
    $r = Invoke-Gate -ManifestPath (Join-Path $temp 'no-such-manifest.json')
    Assert-That -Label 'case 11: gate exit 3 (usage error)' -Condition ($r.code -eq 3) -Detail ('exit ' + $r.code)

    # -----------------------------------------------------------------------
    # 12. everything restored -> PASS again (the negatives were the cause)
    # -----------------------------------------------------------------------
    Write-Host ''
    Write-Host '-- case 12: recovery run --'
    $m12 = New-Manifest -Kind 'formal-release' -Name 'm12-formal-recovered.json'
    Write-Evidence $m12.path
    $r = Invoke-Gate -ManifestPath $m12.path -Extra (Get-EvidenceExtra)
    Assert-That -Label 'case 12: gate exit 0 after restoring the tree' -Condition ($r.code -eq 0) -Detail ('exit ' + $r.code)
    Assert-That -Label 'case 12: bare "check-release: PASS" line' -Condition ($r.text -match '(?m)^check-release: PASS\r?$') -Detail $r.text

    # -----------------------------------------------------------------------
    # 13. annotated tag at the same commit still resolves to the pin
    # -----------------------------------------------------------------------
    Write-Host ''
    Write-Host '-- case 13: annotated tag instead of a lightweight tag --'
    Invoke-Git -Path $core -Arguments @('tag', '-f', '-a', 'v0.1.0', '-m', 'annotated release tag', $coreC2) | Out-Null
    $r = Invoke-Gate -ManifestPath $m12.path -Extra (Get-EvidenceExtra)
    Assert-That -Label 'case 13: gate exit 0 for an annotated tag on the pin' -Condition ($r.code -eq 0) -Detail ('exit ' + $r.code)
    Assert-That -Label 'case 13: verdict PASS' -Condition ($r.text -match 'release gate: PASS \(') -Detail $r.text

    # -----------------------------------------------------------------------
    # 14. a manifest cannot relax the gate for its own kind
    # -----------------------------------------------------------------------
    Write-Host ''
    Write-Host '-- case 14: hand-edited manifest tries to demote required checks --'
    $tampered = Join-Path $temp 'm14-tampered-formal.json'
    $doc = (Get-Content -LiteralPath $m12.path -Raw -Encoding UTF8) | ConvertFrom-Json
    $doc.requirements.tags = 'not-required'
    $doc.requirements.cold_start = 'not-required'
    $doc.requirements.signing = 'not-required'
    ([string]($doc | ConvertTo-Json -Depth 12)) | Set-Content -LiteralPath $tampered -Encoding UTF8
    Invoke-Git -Path $spec -Arguments @('tag', '-d', 'v0.1.0') | Out-Null
    $r = Invoke-Gate -ManifestPath $tampered
    Assert-That -Label 'case 14: gate exit 1 (tags still required for a formal release)' -Condition ($r.code -eq 1) -Detail ('exit ' + $r.code)
    Assert-That -Label 'case 14: tags still checked and FAILED' -Condition ($r.text -match '(?m)^\s+FAILED\s+tags') -Detail $r.text
    Assert-That -Label 'case 14: tags not demoted to NOT-REQUIRED' -Condition (-not ($r.text -match '(?m)^\s+NOT-REQUIRED\s+tags')) -Detail $r.text
    Assert-That -Label 'case 14: cold_start still required and UNVERIFIED' -Condition ($r.text -match '(?m)^\s+UNVERIFIED\s+cold_start') -Detail $r.text
    Invoke-Git -Path $spec -Arguments @('tag', 'v0.1.0') | Out-Null

    # -----------------------------------------------------------------------
    # 15. self-reference guard: a manifest written inside the checkout it
    #     describes cannot claim that the dev commit identifies the tree.
    # -----------------------------------------------------------------------
    Write-Host ''
    Write-Host '-- case 15: manifest written inside repos/holotheca-dev --'
    $inside = Join-Path $dev 'inside-manifest.json'
    $w = Invoke-Script -ScriptPath $writeCandidate -Arguments @('-Workspace', $ws, '-Kind', 'release-candidate', '-Out', $inside, '-Tag', 'v0.1.0', '-ExpectPins', '0')
    Assert-That -Label 'case 15: manifest still written (exit 0)' -Condition ($w.code -eq 0) -Detail ('exit ' + $w.code)
    if (Test-Path -LiteralPath $inside) {
        $doc = (Get-Content -LiteralPath $inside -Raw -Encoding UTF8) | ConvertFrom-Json
        Assert-That -Label 'case 15: dev commit marked unverified' -Condition ([string]$doc.dev_commit.status -eq 'unverified') -Detail ([string]$doc.dev_commit.status)
        Assert-That -Label 'case 15: self_reference_risk recorded' -Condition ($doc.dev_commit.self_reference_risk -eq $true) -Detail 'flag missing'
        Assert-That -Label 'case 15: manifest says why' -Condition ([string]$doc.dev_commit.detail -match 'inside repos/holotheca-dev') -Detail ([string]$doc.dev_commit.detail)
        Remove-Item -LiteralPath $inside -Force
    }
    else {
        Assert-That -Label 'case 15: manifest file exists' -Condition $false -Detail ('missing ' + $inside)
    }

    # ------------------------------------------------------------------------
    # 16. evidence produced for a DIFFERENT candidate must not count
    # ------------------------------------------------------------------------
    Write-Host ''
    Write-Host '-- case 16: evidence names another candidate --'
    $m16 = New-Manifest -Kind 'formal-release' -Name 'm16-formal-foreign-evidence.json'
    Write-Evidence $m16.path
    $foreign1 = (Get-Content -LiteralPath $coldRecord1 -Raw -Encoding UTF8) | ConvertFrom-Json
    $foreign2 = (Get-Content -LiteralPath $coldRecord2 -Raw -Encoding UTF8) | ConvertFrom-Json
    $foreign1.candidate_digest = ('0' * 64)
    $foreign2.candidate_digest = ('0' * 64)
    Write-TextFile -Path $coldRecord1 -Text ((ConvertTo-Json $foreign1 -Depth 12) + "`n")
    Write-TextFile -Path $coldRecord2 -Text ((ConvertTo-Json $foreign2 -Depth 12) + "`n")
    $r = Invoke-Gate -ManifestPath $m16.path -Extra (Get-EvidenceExtra)
    Assert-That -Label 'case 16: gate exit 1 (records not bound)' -Condition ($r.code -eq 1) -Detail ('exit ' + $r.code)
    Assert-That -Label 'case 16: cold start FAILED' -Condition ($r.text -match '(?m)^\s+FAILED\s+cold_start') -Detail $r.text
    Assert-That -Label 'case 16: says the record belongs to another candidate' -Condition ($r.text -match 'belongs to another candidate') -Detail $r.text
    Assert-NoCompletePass -Label 'case 16' -Text $r.text

    # ------------------------------------------------------------------------
    # 17. evidence that does not name a candidate must not count either
    # ------------------------------------------------------------------------
    Write-Host ''
    Write-Host '-- case 17: evidence without a candidate digest --'
    $m17 = New-Manifest -Kind 'formal-release' -Name 'm17-formal-unbound-evidence.json'
    Write-Evidence $m17.path
    $unbound1 = (Get-Content -LiteralPath $coldRecord1 -Raw -Encoding UTF8) | ConvertFrom-Json
    $unbound2 = (Get-Content -LiteralPath $coldRecord2 -Raw -Encoding UTF8) | ConvertFrom-Json
    $unbound1.candidate_digest = ''
    $unbound2.candidate_digest = ''
    Write-TextFile -Path $coldRecord1 -Text ((ConvertTo-Json $unbound1 -Depth 12) + "`n")
    Write-TextFile -Path $coldRecord2 -Text ((ConvertTo-Json $unbound2 -Depth 12) + "`n")
    $r = Invoke-Gate -ManifestPath $m17.path -Extra (Get-EvidenceExtra)
    Assert-That -Label 'case 17: gate exit 1 (records not bound)' -Condition ($r.code -eq 1) -Detail ('exit ' + $r.code)
    Assert-That -Label 'case 17: says a record does not name a candidate' -Condition ($r.text -match 'does not name a candidate') -Detail $r.text
    Assert-NoCompletePass -Label 'case 17' -Text $r.text

    # ------------------------------------------------------------------------
    # 18. candidate identity: every evidence-bearing field changes the digest,
    #     and a missing required field must not produce a usable digest.
    #     This runs on a manifest actually written by write-candidate.ps1.
    # ------------------------------------------------------------------------
    Write-Host ''
    Write-Host '-- case 18: candidate digest covers every evidence field --'
    $m18 = New-Manifest -Kind 'release-candidate' -Name 'm18-candidate-digest.json'
    Assert-That -Label 'case 18: real manifest written' -Condition ($m18.code -eq 0) -Detail ('exit ' + $m18.code)
    $digestDoc = (Get-Content -LiteralPath $m18.path -Raw -Encoding UTF8) | ConvertFrom-Json
    $digestBaseline = Get-HolothecaCandidateDigest -Manifest $digestDoc
    foreach ($field in 'pin_commit', 'dev_commit', 'abi', 'target', 'optimize', 'artifact', 'build_command') {
        $copy = ($digestDoc | ConvertTo-Json -Depth 20) | ConvertFrom-Json
        switch ($field) {
            'pin_commit' { $copy.pins[0].pin_commit = ('a' * 40) }
            'dev_commit' { $copy.dev_commit.value = ('b' * 40) }
            'artifact' { $copy.deliverables[0].sha256 = ('c' * 64) }
            'build_command' { $copy.build_parameters.command = 'zig build -Doptimize=ReleaseFast' }
            default { $copy.build_parameters.$field = 'changed' }
        }
        $changed = (Get-HolothecaCandidateDigest -Manifest $copy) -ne $digestBaseline
        Assert-That -Label ('case 18: digest changes when {0} changes' -f $field) -Condition $changed -Detail 'digest stayed the same'
    }
    foreach ($missing in 'pin_commit', 'dev_value', 'build_abi', 'artifact_sha') {
        $copy = ($digestDoc | ConvertTo-Json -Depth 20) | ConvertFrom-Json
        switch ($missing) {
            'pin_commit' { $copy.pins[0].PSObject.Properties.Remove('pin_commit') }
            'dev_value' { $copy.dev_commit.PSObject.Properties.Remove('value') }
            'build_abi' { $copy.build_parameters.PSObject.Properties.Remove('abi') }
            'artifact_sha' { $copy.deliverables[0].PSObject.Properties.Remove('sha256') }
        }
        $threw = $false
        try { $null = Get-HolothecaCandidateDigest -Manifest $copy } catch { $threw = $true }
        Assert-That -Label ('case 18: a digest is refused when {0} is missing' -f $missing) -Condition $threw -Detail 'no error was raised'
    }
    $legacy = ($digestDoc | ConvertTo-Json -Depth 20) | ConvertFrom-Json
    $legacy.pins[0] | Add-Member -NotePropertyName commit -NotePropertyValue $legacy.pins[0].pin_commit
    $legacy.pins[0].PSObject.Properties.Remove('pin_commit')
    $threw = $false
    try { $null = Get-HolothecaCandidateDigest -Manifest $legacy } catch { $threw = $true }
    Assert-That -Label 'case 18: the legacy commit field does not replace pin_commit' -Condition $threw -Detail 'legacy field was accepted'

    # ------------------------------------------------------------------------
    # 19-21. Formal R4 needs TWO distinct full clean runs, and SkipGate output
    #        is never R4 evidence.
    # ------------------------------------------------------------------------
    Write-Host ''
    Write-Host '-- case 19-21: formal R4 evidence must describe two distinct full runs --'
    $m19 = New-Manifest -Kind 'formal-release' -Name 'm19-formal-one-log.json'
    Write-Evidence $m19.path
    $r = Invoke-Gate -ManifestPath $m19.path -Extra @('-ColdEvidence', $coldLog, '-SignatureEvidence', $signLog)
    Assert-That -Label 'case 19: one cold log is not enough for a formal release' -Condition ($r.code -eq 2) -Detail ('exit ' + $r.code)
    Assert-That -Label 'case 19: the gate asks for structured records of two clean runs' -Condition ($r.text -match 'structured build records') -Detail $r.text

    $m20 = New-Manifest -Kind 'formal-release' -Name 'm20-formal-same-run.json'
    Write-Evidence $m20.path
    $record1Doc = (Get-Content -LiteralPath $coldRecord1 -Raw -Encoding UTF8) | ConvertFrom-Json
    $record2Doc = (Get-Content -LiteralPath $coldRecord2 -Raw -Encoding UTF8) | ConvertFrom-Json
    $record2Doc.run_id = [string]$record1Doc.run_id
    Write-TextFile -Path $coldRecord2 -Text ((ConvertTo-Json $record2Doc -Depth 12) + "`n")
    $r = Invoke-Gate -ManifestPath $m20.path -Extra (Get-EvidenceExtra)
    Assert-That -Label 'case 20: the same run id twice is not two runs' -Condition ($r.code -eq 1) -Detail ('exit ' + $r.code)
    Assert-That -Label 'case 20: the gate names the reused run id' -Condition ($r.text -match 'share a run_id') -Detail $r.text

    $m21 = New-Manifest -Kind 'formal-release' -Name 'm21-formal-skipgate.json'
    Write-Evidence $m21.path
    $skipRecord = (Get-Content -LiteralPath $coldRecord1 -Raw -Encoding UTF8) | ConvertFrom-Json
    $skipRecord.gate = 'skipped'
    Write-TextFile -Path $coldRecord1 -Text ((ConvertTo-Json $skipRecord -Depth 12) + "`n")
    $r = Invoke-Gate -ManifestPath $m21.path -Extra (Get-EvidenceExtra)
    Assert-That -Label 'case 21: a SkipGate run is not R4 evidence' -Condition ($r.code -eq 1) -Detail ('exit ' + $r.code)
    Assert-NoCompletePass -Label 'case 21' -Text $r.text

    # ------------------------------------------------------------------------
    # 22. Canonical comparison normalizes named PE fields only, and lock
    #     structure is compared only after every binding verified.
    # ------------------------------------------------------------------------
    Write-Host ''
    Write-Host '-- case 22: canonical normalization and lock bindings --'
    function New-TestPe([int]$timestamp, [byte[]]$guid, [string]$pdb) {
        $bytes = New-Object byte[] 0x400
        $bytes[0] = 0x4D; $bytes[1] = 0x5A
        [System.BitConverter]::GetBytes([int]0x80).CopyTo($bytes, 0x3C)
        $bytes[0x80] = 0x50; $bytes[0x81] = 0x45; $bytes[0x82] = 0; $bytes[0x83] = 0
        $coff = 0x84
        [System.BitConverter]::GetBytes([uint16]0x8664).CopyTo($bytes, $coff)
        [System.BitConverter]::GetBytes([uint16]1).CopyTo($bytes, $coff + 2)
        [System.BitConverter]::GetBytes([uint32]$timestamp).CopyTo($bytes, $coff + 4)
        [System.BitConverter]::GetBytes([uint16]0xE0).CopyTo($bytes, $coff + 16)
        $opt = $coff + 20
        [System.BitConverter]::GetBytes([uint16]0x20B).CopyTo($bytes, $opt)
        [System.BitConverter]::GetBytes([uint32]0x1000).CopyTo($bytes, $opt + 112 + 48)
        [System.BitConverter]::GetBytes([uint32]28).CopyTo($bytes, $opt + 112 + 52)
        $section = $opt + 0xE0
        [System.BitConverter]::GetBytes([uint32]0x1000).CopyTo($bytes, $section + 12)
        [System.BitConverter]::GetBytes([uint32]0x200).CopyTo($bytes, $section + 16)
        [System.BitConverter]::GetBytes([uint32]0x200).CopyTo($bytes, $section + 20)
        $entry = 0x200
        [System.BitConverter]::GetBytes([uint32]$timestamp).CopyTo($bytes, $entry + 4)
        [System.BitConverter]::GetBytes([uint32]2).CopyTo($bytes, $entry + 12)
        [System.BitConverter]::GetBytes([uint32](24 + $pdb.Length)).CopyTo($bytes, $entry + 16)
        [System.BitConverter]::GetBytes([uint32]0x240).CopyTo($bytes, $entry + 24)
        $bytes[0x240] = 0x52; $bytes[0x241] = 0x53; $bytes[0x242] = 0x44; $bytes[0x243] = 0x53
        $guid.CopyTo($bytes, 0x244)
        [System.BitConverter]::GetBytes([uint32]1).CopyTo($bytes, 0x254)
        [System.Text.Encoding]::ASCII.GetBytes($pdb).CopyTo($bytes, 0x258)
        return $bytes
    }
    $peA = New-TestPe -timestamp 1000 -guid ([byte[]](1..16)) -pdb 'build-a\x.pdb'
    $peB = New-TestPe -timestamp 2000 -guid ([byte[]](2..17)) -pdb 'build-b\x.pdb'
    $peC = [byte[]]$peA.Clone()
    $peC[0x300] = 0xAA
    $pePathA = Join-Path $temp 'a.dll'
    $pePathB = Join-Path $temp 'b.dll'
    $pePathC = Join-Path $temp 'c.dll'
    [System.IO.File]::WriteAllBytes($pePathA, $peA)
    [System.IO.File]::WriteAllBytes($pePathB, $peB)
    [System.IO.File]::WriteAllBytes($pePathC, $peC)
    $detailA = Get-HolothecaArtifactDigest -Path $pePathA -Canonical -Detailed
    $detailB = Get-HolothecaArtifactDigest -Path $pePathB -Canonical -Detailed
    $rawA = (Get-FileHash -LiteralPath $pePathA -Algorithm SHA256).Hash.ToLower()
    $rawB = (Get-FileHash -LiteralPath $pePathB -Algorithm SHA256).Hash.ToLower()
    Assert-That -Label 'case 22: raw PE digests differ' -Condition ($rawA -ne $rawB) -Detail 'raw digests matched'
    Assert-That -Label 'case 22: canonical digests match when only named fields differ' -Condition ($detailA.sha256 -eq $detailB.sha256) -Detail ($detailA.sha256 + ' / ' + $detailB.sha256)
    foreach ($field in 'coff.timestamp', 'debug[0].timestamp', 'rsds[0].guid', 'rsds[0].pdb_path') {
        Assert-That -Label ('case 22: normalization names {0}' -f $field) -Condition ($detailA.normalizations -contains $field) -Detail (($detailA.normalizations) -join ',')
    }
    $detailC = Get-HolothecaArtifactDigest -Path $pePathC -Canonical -Detailed
    Assert-That -Label 'case 22: an unnamed byte change still changes the canonical digest' -Condition ($detailC.sha256 -ne $detailA.sha256) -Detail 'canonical digest did not change'
    $textPath = Join-Path $temp 'note.txt'
    [System.IO.File]::WriteAllText($textPath, ('sha ' + ('e' * 64) + "`n"))
    $textRaw = (Get-FileHash -LiteralPath $textPath -Algorithm SHA256).Hash.ToLower()
    $textCanonical = Get-HolothecaArtifactDigest -Path $textPath -Canonical
    Assert-That -Label 'case 22: a non-PE file is compared by raw bytes, not masked' -Condition ($textCanonical -eq $textRaw) -Detail 'text digest was masked'

    $lockDirA = Join-Path $temp 'lock-a'
    $lockDirB = Join-Path $temp 'lock-b'
    New-Item -ItemType Directory -Force -Path $lockDirA, $lockDirB | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $lockDirA 'p.dll'), 'plugin one')
    [System.IO.File]::WriteAllText((Join-Path $lockDirB 'p.dll'), 'plugin two')
    $hashA = (Get-FileHash -LiteralPath (Join-Path $lockDirA 'p.dll') -Algorithm SHA256).Hash.ToLower()
    $hashB = (Get-FileHash -LiteralPath (Join-Path $lockDirB 'p.dll') -Algorithm SHA256).Hash.ToLower()
    foreach ($pair in @(@($lockDirA, $hashA), @($lockDirB, $hashB))) {
        $lockDoc = [ordered]@{ version = 1; plugins = @([ordered]@{ id = 'p'; path = 'p.dll'; sha256 = $pair[1] }) }
        [System.IO.File]::WriteAllText((Join-Path $pair[0] 'plugins.lock'), (($lockDoc | ConvertTo-Json -Depth 5) + "`n"))
    }
    Assert-That -Label 'case 22: each lock verifies against its own DLL' -Condition ((Test-HolothecaPluginLock -LockPath (Join-Path $lockDirA 'plugins.lock')).status -eq 'verified' -and (Test-HolothecaPluginLock -LockPath (Join-Path $lockDirB 'plugins.lock')).status -eq 'verified') 'binding check failed'
    $structureA = Get-HolothecaPluginLockStructure -LockPath (Join-Path $lockDirA 'plugins.lock')
    $structureB = Get-HolothecaPluginLockStructure -LockPath (Join-Path $lockDirB 'plugins.lock')
    Assert-That -Label 'case 22: two builds with different DLL bytes share lock structure' -Condition ($structureA -eq $structureB) -Detail 'structure digests differ'
    $badLock = (Get-Content -LiteralPath (Join-Path $lockDirA 'plugins.lock') -Raw -Encoding UTF8) | ConvertFrom-Json
    $badLock.plugins[0].sha256 = ('0' * 64)
    [System.IO.File]::WriteAllText((Join-Path $lockDirA 'bad.lock'), ((ConvertTo-Json $badLock -Depth 5) + "`n"))
    Assert-That -Label 'case 22: an unverified lock cannot produce a structure digest' -Condition ((Test-HolothecaPluginLock -LockPath (Join-Path $lockDirA 'bad.lock')).status -eq 'failed') 'tampered lock passed'

    # ------------------------------------------------------------------------
    # 23-27. Structured-record comparison: two builds that agree with each other
    #        must still agree with the candidate.
    # ------------------------------------------------------------------------
    Write-Host ''
    Write-Host '-- case 23-27: candidate vs two-build comparison --'
    $m23 = New-Manifest -Kind 'formal-release' -Name 'm23-formal-compare.json'
    Write-Evidence $m23.path

    # 23. Both builds share a changed artifact, but the candidate differs.
    $r1 = (Get-Content -LiteralPath $coldRecord1 -Raw -Encoding UTF8) | ConvertFrom-Json
    $r2 = (Get-Content -LiteralPath $coldRecord2 -Raw -Encoding UTF8) | ConvertFrom-Json
    $firstKey = @($r1.artifacts.PSObject.Properties.Name)[0]
    $r1.artifacts.$firstKey.canonical = ('d' * 64)
    $r2.artifacts.$firstKey.canonical = ('d' * 64)
    Write-TextFile -Path $coldRecord1 -Text ((ConvertTo-Json $r1 -Depth 12) + "`n")
    Write-TextFile -Path $coldRecord2 -Text ((ConvertTo-Json $r2 -Depth 12) + "`n")
    $r = Invoke-Gate -ManifestPath $m23.path -Extra (Get-EvidenceExtra)
    Assert-That -Label 'case 23: two builds that agree with each other but not the candidate fail' -Condition ($r.code -eq 1) -Detail ('exit ' + $r.code)
    Assert-That -Label 'case 23: the gate names the candidate content difference' -Condition ($r.text -match 'canonical content differs') -Detail $r.text

    # 24. Both builds miss the same deliverable.
    Write-Evidence $m23.path
    $r1 = (Get-Content -LiteralPath $coldRecord1 -Raw -Encoding UTF8) | ConvertFrom-Json
    $r2 = (Get-Content -LiteralPath $coldRecord2 -Raw -Encoding UTF8) | ConvertFrom-Json
    $r1.artifacts.PSObject.Properties.Remove($firstKey)
    $r2.artifacts.PSObject.Properties.Remove($firstKey)
    Write-TextFile -Path $coldRecord1 -Text ((ConvertTo-Json $r1 -Depth 12) + "`n")
    Write-TextFile -Path $coldRecord2 -Text ((ConvertTo-Json $r2 -Depth 12) + "`n")
    $r = Invoke-Gate -ManifestPath $m23.path -Extra (Get-EvidenceExtra)
    Assert-That -Label 'case 24: both builds missing the same deliverable fail' -Condition ($r.code -eq 1) -Detail ('exit ' + $r.code)
    Assert-That -Label 'case 24: the gate names the missing deliverable' -Condition ($r.text -match 'missing from the build') -Detail $r.text

    # 25. External evidence with logs only: counts are not content.
    Write-Evidence $m23.path
    $r = Invoke-Gate -ManifestPath $m23.path -Extra @('-ColdEvidence', $coldLog, '-ColdEvidence2', $coldLog2, '-SignatureEvidence', $signLog)
    Assert-That -Label 'case 25: log-only external evidence is not a R4 pass' -Condition ($r.code -eq 2) -Detail ('exit ' + $r.code)
    Assert-That -Label 'case 25: the gate demands structured records' -Condition ($r.text -match 'structured build records') -Detail $r.text

    # 26. The two builds used different build parameters than the candidate.
    Write-Evidence $m23.path
    $r1 = (Get-Content -LiteralPath $coldRecord1 -Raw -Encoding UTF8) | ConvertFrom-Json
    $r2 = (Get-Content -LiteralPath $coldRecord2 -Raw -Encoding UTF8) | ConvertFrom-Json
    $r1.build_parameters.abi = '99'
    $r2.build_parameters.abi = '99'
    Write-TextFile -Path $coldRecord1 -Text ((ConvertTo-Json $r1 -Depth 12) + "`n")
    Write-TextFile -Path $coldRecord2 -Text ((ConvertTo-Json $r2 -Depth 12) + "`n")
    $r = Invoke-Gate -ManifestPath $m23.path -Extra (Get-EvidenceExtra)
    Assert-That -Label 'case 26: build parameters that differ from the candidate fail' -Condition ($r.code -eq 1) -Detail ('exit ' + $r.code)
    Assert-That -Label 'case 26: the gate names the ABI difference' -Condition ($r.text -match 'build parameter abi') -Detail $r.text

    # 27. A plain-text file has no approved normalization: a raw-only change
    #     must fail (the previous fixture wrongly expected a pass).
    Write-Evidence $m23.path
    $r1 = (Get-Content -LiteralPath $coldRecord1 -Raw -Encoding UTF8) | ConvertFrom-Json
    $r2 = (Get-Content -LiteralPath $coldRecord2 -Raw -Encoding UTF8) | ConvertFrom-Json
    $r1.artifacts.$firstKey.raw = ('e' * 64)
    $r2.artifacts.$firstKey.raw = ('e' * 64)
    Write-TextFile -Path $coldRecord1 -Text ((ConvertTo-Json $r1 -Depth 12) + "`n")
    Write-TextFile -Path $coldRecord2 -Text ((ConvertTo-Json $r2 -Depth 12) + "`n")
    $r = Invoke-Gate -ManifestPath $m23.path -Extra (Get-EvidenceExtra)
    Assert-That -Label 'case 27: a raw-only change to an ordinary file fails' -Condition ($r.code -eq 1) -Detail ('exit ' + $r.code)
    Assert-That -Label 'case 27: the gate says the ordinary raw content differs' -Condition ($r.text -match 'ordinary file raw content differs') -Detail $r.text

    # 28. Positive comparator control: two real PE copies differing only in the
    #     approved COFF/RSDS fields pass, with the normalized fields named.
    $peCandidateDir = Join-Path $temp 'pe-candidate'
    $peBuildDir = Join-Path $temp 'pe-build'
    New-Item -ItemType Directory -Force -Path $peCandidateDir, $peBuildDir | Out-Null
    [System.IO.File]::WriteAllBytes((Join-Path $peCandidateDir 'a.dll'),
        (New-TestPe -timestamp 1000 -guid ([byte[]](1..16)) -pdb 'build-a\x.pdb'))
    [System.IO.File]::WriteAllBytes((Join-Path $peBuildDir 'a.dll'),
        (New-TestPe -timestamp 2000 -guid ([byte[]](2..17)) -pdb 'build-b\x.pdb'))
    $peCandidateRecord = Get-HolothecaDeliveryRecord -BuildDir $peCandidateDir
    $peBuildRecord = Get-HolothecaDeliveryRecord -BuildDir $peBuildDir
    $peCompare = Compare-HolothecaDeliveryRecord -CandidateRecord $peCandidateRecord `
        -BuildRecord $peBuildRecord -Scope @('a.dll')
    Assert-That -Label 'case 28: a real PE with only approved field changes passes' -Condition ($peCompare.status -eq 'verified') -Detail $peCompare.detail
    Assert-That -Label 'case 28: the PE difference is recorded as build-identity-only' -Condition ($peCompare.identity_only -contains 'a.dll') -Detail (($peCompare.identity_only) -join ',')
    Assert-That -Label 'case 28: the PE record names the normalized fields' -Condition (
        (@($peCandidateRecord['a.dll'].normalizations) -contains 'rsds[0].guid') -and
        (@($peCandidateRecord['a.dll'].normalizations) -contains 'rsds[0].pdb_path')) -Detail 'normalization names missing'

    # 29. The four malformed-record counterexamples through the external path.
    $m29 = New-Manifest -Kind 'formal-release' -Name 'm29-formal-malformed.json'
    foreach ($mutation in 'missing-flag', 'absent-raw', 'raw-only', 'zero-bytes') {
        Write-Evidence $m29.path
        $r1 = (Get-Content -LiteralPath $coldRecord1 -Raw -Encoding UTF8) | ConvertFrom-Json
        $r2 = (Get-Content -LiteralPath $coldRecord2 -Raw -Encoding UTF8) | ConvertFrom-Json
        $key = @($r1.artifacts.PSObject.Properties.Name)[0]
        $entry1 = $r1.artifacts.PSObject.Properties[$key].Value
        $entry2 = $r2.artifacts.PSObject.Properties[$key].Value
        switch ($mutation) {
            'missing-flag' { $entry1.missing = $true; $entry2.missing = $true }
            'absent-raw' {
                $entry1.PSObject.Properties.Remove('raw')
                $entry2.PSObject.Properties.Remove('raw')
            }
            'raw-only' { $entry1.raw = ('b' * 64); $entry2.raw = ('b' * 64) }
            'zero-bytes' { $entry1.bytes = 0; $entry2.bytes = 0 }
        }
        Write-TextFile -Path $coldRecord1 -Text ((ConvertTo-Json $r1 -Depth 12) + "`n")
        Write-TextFile -Path $coldRecord2 -Text ((ConvertTo-Json $r2 -Depth 12) + "`n")
        $r = Invoke-Gate -ManifestPath $m29.path -Extra (Get-EvidenceExtra)
        Assert-That -Label ('case 29: malformed record ({0}) is rejected' -f $mutation) -Condition ($r.code -eq 1) -Detail ('exit ' + $r.code)
    }

    # 30. gate_exit must be present and an integer before it is compared to 0.
    Write-Evidence $m29.path
    $r1 = (Get-Content -LiteralPath $coldRecord1 -Raw -Encoding UTF8) | ConvertFrom-Json
    $r2 = (Get-Content -LiteralPath $coldRecord2 -Raw -Encoding UTF8) | ConvertFrom-Json
    $r1.PSObject.Properties.Remove('gate_exit')
    $r2.PSObject.Properties.Remove('gate_exit')
    Write-TextFile -Path $coldRecord1 -Text ((ConvertTo-Json $r1 -Depth 12) + "`n")
    Write-TextFile -Path $coldRecord2 -Text ((ConvertTo-Json $r2 -Depth 12) + "`n")
    $r = Invoke-Gate -ManifestPath $m29.path -Extra (Get-EvidenceExtra)
    Assert-That -Label 'case 30: a missing gate_exit is rejected' -Condition ($r.code -eq 1) -Detail ('exit ' + $r.code)
    Assert-That -Label 'case 30: the gate says gate_exit is missing' -Condition ($r.text -match 'no gate_exit' -or $r.text -match 'gate_exit is not an integer') -Detail $r.text

    # 31. A plugins.lock whose bindings are not verified cannot pass on structure.
    Write-Evidence $m29.path
    $r1 = (Get-Content -LiteralPath $coldRecord1 -Raw -Encoding UTF8) | ConvertFrom-Json
    $r2 = (Get-Content -LiteralPath $coldRecord2 -Raw -Encoding UTF8) | ConvertFrom-Json
    foreach ($record in @($r1, $r2)) {
        $lockEntry = $record.artifacts.PSObject.Properties['plugins.lock'].Value
        $lockEntry.lock_status = 'failed'
    }
    Write-TextFile -Path $coldRecord1 -Text ((ConvertTo-Json $r1 -Depth 12) + "`n")
    Write-TextFile -Path $coldRecord2 -Text ((ConvertTo-Json $r2 -Depth 12) + "`n")
    $r = Invoke-Gate -ManifestPath $m29.path -Extra (Get-EvidenceExtra)
    Assert-That -Label 'case 31: unverified lock bindings are rejected' -Condition ($r.code -eq 1) -Detail ('exit ' + $r.code)
    Assert-That -Label 'case 31: the gate says the lock is not verified' -Condition ($r.text -match 'lock bindings are not verified') -Detail $r.text

    # 32. Two runs must not point at the same build directory.
    Write-Evidence $m29.path
    $r1 = (Get-Content -LiteralPath $coldRecord1 -Raw -Encoding UTF8) | ConvertFrom-Json
    $r2 = (Get-Content -LiteralPath $coldRecord2 -Raw -Encoding UTF8) | ConvertFrom-Json
    $r2.root = [string]$r1.root
    Write-TextFile -Path $coldRecord2 -Text ((ConvertTo-Json $r2 -Depth 12) + "`n")
    $r = Invoke-Gate -ManifestPath $m29.path -Extra (Get-EvidenceExtra)
    Assert-That -Label 'case 32: two runs sharing one build directory fail' -Condition ($r.code -eq 1) -Detail ('exit ' + $r.code)
    Assert-That -Label 'case 32: the gate names the shared directory' -Condition ($r.text -match 'point at the same build directory') -Detail $r.text

    # 33. A run must not reuse the candidate build directory.
    Write-Evidence $m29.path
    $r1 = (Get-Content -LiteralPath $coldRecord1 -Raw -Encoding UTF8) | ConvertFrom-Json
    $r1.root = $ws
    Write-TextFile -Path $coldRecord1 -Text ((ConvertTo-Json $r1 -Depth 12) + "`n")
    $r = Invoke-Gate -ManifestPath $m29.path -Extra (Get-EvidenceExtra)
    Assert-That -Label 'case 33: a run reusing the candidate directory fails' -Condition ($r.code -eq 1) -Detail ('exit ' + $r.code)
    Assert-That -Label 'case 33: the gate names the candidate/run collision' -Condition ($r.text -match 'candidate and run 1 point at the same build directory') -Detail $r.text
}
finally {
    if ($Keep) {
        Write-Host ''
        Write-Host ('kept temp tree: {0}' -f $temp)
    }
    else {
        if (Test-Path -LiteralPath $temp) {
            Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
        }
        Write-Host ''
        Assert-That -Label 'temp tree removed' -Condition (-not (Test-Path -LiteralPath $temp)) -Detail ('still present: ' + $temp)
    }
}

Write-Host ''
Write-Host ('== harness summary: {0} passed, {1} failed ==' -f $script:passCount, $script:failCount)
if ($script:failCount -gt 0) {
    Write-Host 'test-release-gate: FAILED'
    exit 1
}
Write-Host 'test-release-gate: ok'
exit 0
