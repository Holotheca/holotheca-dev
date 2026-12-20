# SPDX-License-Identifier: Apache-2.0
# WP06/I4 M4 cross-package integration sample (J01-J05, J08).
#
# Small-sample glue that is NOT a replacement for the per-package harnesses:
# one logical sample is carried through the real CLI across the package
# boundaries and checked at each one, with tamper negatives:
#   * store -> legacy index + holotext-v1 index -> index query / store SQL /
#     store-query surfaces; cross-environment mount with wrong-field rejection;
#   * history (three OCR versions, one shared-pool image, old reader lease,
#     explicit retain) -> policy/GC -> standalone release -> cold/offline replay
#     after the source repo and the shared pool are detached;
#   * same tokens are found by the new index, SQL and release search; a copy
#     of the release and of the index is tampered with and must be rejected or
#     must visibly fall back;
#   * missing current history volume blocks standalone export; an unrelated
#     old volume does not; GC/pool reclaim keep the still-referenced pool blob.
# J01 (region crop/composition/provenance) is exercised by object-actions.ps1
# through conformance/run.ps1; this script checks that the object surface is
# present and leaves the J01 public regression to that harness.
#
# Usage (cwd = workspace root or anywhere):
#   powershell.exe -NoProfile -File repos\holotheca-dev\scripts\m4-integration.ps1 `
#       -Cli <fresh-holotheca.exe> [-RepoRoot <workspace>] [-WorkDir <dir>] [-KeepWork]
#   pwsh -NoProfile -File ... (same arguments)
# ASCII-only: Windows PowerShell 5.1 decodes a BOM-less .ps1 as ANSI.
param([string]$Cli = '', [string]$RepoRoot = '', [string]$WorkDir = '', [switch]$KeepWork)
$ErrorActionPreference = 'Continue'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$here = $PSScriptRoot
$dev = Split-Path -Parent $here
$reposDir = Split-Path -Parent $dev
$workspace = Split-Path -Parent $reposDir
if ([string]::IsNullOrWhiteSpace($RepoRoot)) { $RepoRoot = $workspace }
if ([string]::IsNullOrWhiteSpace($Cli)) {
    if (-not [string]::IsNullOrWhiteSpace($env:HOLOTHECA_CLI)) { $Cli = $env:HOLOTHECA_CLI }
    else { $Cli = Join-Path $RepoRoot '.work\build\holotheca.exe' }
}
if (-not (Test-Path -LiteralPath $Cli -PathType Leaf)) { Write-Host ("m4-integration: CLI not found: {0}" -f $Cli); exit 2 }
if ([string]::IsNullOrWhiteSpace($WorkDir)) { $WorkDir = Join-Path $env:TEMP ('holotheca-m4-' + [guid]::NewGuid().ToString('N')) }
$WorkDir = [System.IO.Path]::GetFullPath($WorkDir)
New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null

$failed = 0; $checks = 0
function Check([string]$name, [bool]$condition) {
    $script:checks++
    if ($condition) { Write-Host ("PASS {0}" -f $name) } else { Write-Host ("FAIL {0}" -f $name); $script:failed++ }
}
function Invoke-Cli([string[]]$Arguments) {
    $errFile = Join-Path $WorkDir ('stderr-' + [guid]::NewGuid().ToString('N') + '.txt')
    $out = (& $Cli @Arguments 2>$errFile | Out-String)
    $code = $LASTEXITCODE
    $err = ''
    if (Test-Path -LiteralPath $errFile) {
        $err = ([System.IO.File]::ReadAllText($errFile, [System.Text.Encoding]::UTF8)).Trim()
        Remove-Item -LiteralPath $errFile -Force -ErrorAction SilentlyContinue
    }
    $j = $null
    if (-not [string]::IsNullOrWhiteSpace($out)) { try { $j = $out.Trim() | ConvertFrom-Json } catch { } }
    return @{ Code = $code; Text = $out.Trim(); Err = $err; Json = $j }
}
function Write-Text([string]$Path, [string]$Text) {
    $d = Split-Path -Parent $Path
    if ($d -and -not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}
function Write-Bytes([string]$Path, [byte[]]$Bytes) {
    $d = Split-Path -Parent $Path
    if ($d -and -not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
    [System.IO.File]::WriteAllBytes($Path, $Bytes)
}
function Read-Text([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    return [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
}
function Tree-Hash([string]$root) {
    $files = Get-ChildItem -LiteralPath $root -Recurse -File -ErrorAction SilentlyContinue | Sort-Object FullName
    $sb = New-Object System.Text.StringBuilder
    foreach ($f in $files) {
        $h = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash.ToLower()
        [void]$sb.Append($f.FullName.Substring($root.Length).Replace('\','/') + '|' + $h + ';')
    }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $bytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($sb.ToString())) } finally { $sha.Dispose() }
    return ([BitConverter]::ToString($bytes).Replace('-','').ToLower())
}
function Same-Seq($a, $b) {
    if ($null -eq $a -and $null -eq $b) { return $true }
    if ($null -eq $a -or $null -eq $b) { return $false }
    $aa = @($a); $bb = @($b)
    if ($aa.Count -ne $bb.Count) { return $false }
    for ($i = 0; $i -lt $aa.Count; $i++) { if ([string]$aa[$i] -ne [string]$bb[$i]) { return $false } }
    return $true
}
function Blob-Count([string]$pool) {
    $d = Join-Path $pool 'blobs'
    if (-not (Test-Path -LiteralPath $d)) { return 0 }
    return (Get-ChildItem -LiteralPath $d -File -ErrorAction SilentlyContinue | Measure-Object).Count
}
function Log-Map([string]$repo) {
    $r = Invoke-Cli @('history','log',$repo)
    $m = @{}
    if ($r.Json -and $r.Json.commits) { foreach ($c in $r.Json.commits) { $m[[string]$c.commit] = [string]$c.state } }
    return $m
}

$root = Join-Path $WorkDir ('run-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $root | Out-Null
$holders = New-Object System.Collections.Generic.List[object]
function New-Holder([string]$repo, [string]$commit, [int]$seconds) {
    $out = Join-Path $root ('hold-' + [guid]::NewGuid().ToString('N') + '.out')
    $p = Start-Process -FilePath $Cli -ArgumentList @('history','hold',$repo,$commit,'--seconds',[string]$seconds) -PassThru -WindowStyle Hidden -RedirectStandardOutput $out
    $readers = Join-Path $repo '.holorepo\readers'
    for ($i = 0; $i -lt 100; $i++) {
        Start-Sleep -Milliseconds 100
        if ((Test-Path -LiteralPath $readers) -and ((Get-ChildItem -LiteralPath $readers -File -ErrorAction SilentlyContinue | Measure-Object).Count -gt 0)) { break }
    }
    return $p
}
function Stop-Holders([object[]]$processes, [string]$repo) {
    foreach ($p in $processes) { try { if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } } catch { } }
    Start-Sleep -Milliseconds 300
    $readers = Join-Path $repo '.holorepo\readers'
    if (Test-Path -LiteralPath $readers) { Get-ChildItem -LiteralPath $readers -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue }
}

try {
    # -------------------- J08 preconditions: surfaces + contract ------------
    $probe = (& $Cli history help 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0 -or $probe -notmatch 'holotheca history') { Write-Host 'm4-integration: CLI has no history surface; pass a fresh -Cli'; exit 2 }
    $probe = (& $Cli release help 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0 -or $probe -notmatch 'holotheca release') { Write-Host 'm4-integration: CLI has no release surface; pass a fresh -Cli'; exit 2 }
    $probe = (& $Cli index help 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0 -or $probe -notmatch 'holotheca index') { Write-Host 'm4-integration: CLI has no index surface; pass a fresh -Cli'; exit 2 }
    $surfaceProbe = ''
    foreach ($s in @('object','volume')) {
        $t = (& $Cli $s help 2>&1 | Out-String)
        if ($LASTEXITCODE -eq 0) { $surfaceProbe += $s + ' ' }
    }
    Check 'J08 CLI exposes history/release/index/object/volume surfaces' ($surfaceProbe -match 'object' -and $surfaceProbe -match 'volume')
    $contract = Join-Path $PSScriptRoot 'check-contract.ps1'
    if (Test-Path -LiteralPath $contract) {
        $shellExe = (Get-Process -Id $PID).Path
        $ccOut = (& $shellExe -NoProfile -File $contract 2>&1 | Out-String)
        $ccCode = $LASTEXITCODE
        Check 'J08 check-contract.ps1 ok (ABI + single component manifest + no contract copies)' ($ccCode -eq 0 -and $ccOut -match 'check-contract: ok')
    }
    else {
        Check 'J08 check-contract.ps1 available next to m4-integration.ps1' $false
    }

    # -------------------- J05/J08: store -> indexes -> SQL / CLI ------------
    $store = Join-Path $root 'store'
    New-Item -ItemType Directory -Force -Path $store | Out-Null
    $sb = New-Object System.Text.StringBuilder
    for ($i = 0; $i -lt 8; $i++) {
        $text = 'alpha beta gamma unique' + $i
        if ($i -eq 0) { $text = 'gamma-v3 CURRENT-TEXT linktoken alpha beta' }
        $line = '{"id":"d' + $i + '","type":"page","props":{"text":"' + $text + '"}}'
        [void]$sb.Append($line + "`n")
    }
    Write-Text (Join-Path $store 'nodes.jsonl') $sb.ToString()
    $nodesHash = (Get-FileHash -LiteralPath (Join-Path $store 'nodes.jsonl') -Algorithm SHA256).Hash

    $r = Invoke-Cli @('store-text-index', $store, 'text')
    Check 'legacy WP01 text index builds for the M4 store' ($r.Code -eq 0)
    $r = Invoke-Cli @('index', 'build', $store, 'text', '--slice-postings', '12', '--fanin', '2', '--target-segments', '2', '--deep-verify', '--name', 'default')
    $build = $r.Json
    Check 'holotext-v1 index builds with forced slices/fan-in and deep verify' ($r.Code -eq 0 -and $null -ne $build -and $build.built -eq $true -and $build.raw_slices -ge 2 -and $build.segments -ge 1 -and $build.doc_count -eq 8 -and $build.identity_sha256.Length -eq 64)
    if ($null -ne $build) { Write-Host ("INFO index build raw={0} passes={1} segments={2} postings={3} bytes={4} elapsed_s={5}" -f $build.raw_slices, $build.merge_passes, $build.segments, $build.postings, $build.index_bytes, $build.elapsed_seconds) }
    Check 'store nodes.jsonl is byte-identical after index build' ((Get-FileHash -LiteralPath (Join-Path $store 'nodes.jsonl') -Algorithm SHA256).Hash -eq $nodesHash)
    $r = Invoke-Cli @('index', 'verify', $store, '--deep')
    Check 'index verify --deep reports decoded postings' ($r.Code -eq 0 -and $null -ne $r.Json -and $r.Json.verified -eq $true -and $r.Json.deep -eq $true -and $r.Json.checks.postings -eq 'decoded')
    $r = Invoke-Cli @('index', 'status', $store)
    Check 'index status reports the verified active default mount' ($r.Code -eq 0 -and $null -ne $r.Json -and $r.Json.state -eq 'ok' -and $r.Json.active_mount -eq 'default' -and $r.Json.registry.mounts.Count -eq 1 -and $r.Json.registry.active -eq 'default')

    # 1. index parity across auto/v1/legacy/scan for the shared token and a phrase.
    $qToken = Invoke-Cli @('index', 'query', $store, 'linktoken', '--mode', 'and', '--source', 'auto')
    Check 'index query linktoken answers from v1 with exactly doc d0' ($qToken.Code -eq 0 -and $null -ne $qToken.Json -and $qToken.Json.source -eq 'v1' -and $qToken.Json.status -eq 'ok' -and $qToken.Json.count -eq 1 -and (Same-Seq $qToken.Json.hits @(0)))
    $qPhrase = Invoke-Cli @('index', 'query', $store, 'linktoken alpha', '--mode', 'phrase', '--source', 'auto')
    $qOk = ($qToken.Code -eq 0 -and $qPhrase.Code -eq 0 -and $null -ne $qToken.Json -and $null -ne $qPhrase.Json)
    foreach ($q in @(@{ N = 'linktoken AND'; Mode = 'and'; Q = 'linktoken'; Ref = $qToken }, @{ N = 'linktoken alpha PHRASE'; Mode = 'phrase'; Q = 'linktoken alpha'; Ref = $qPhrase })) {
        $legacy = Invoke-Cli @('index', 'query', $store, $q.Q, '--mode', $q.Mode, '--source', 'legacy')
        $v1 = Invoke-Cli @('index', 'query', $store, $q.Q, '--mode', $q.Mode, '--source', 'v1')
        $scan = Invoke-Cli @('index', 'query', $store, $q.Q, '--mode', $q.Mode, '--source', 'scan')
        $qOk = ($qOk -and $legacy.Code -eq 0 -and $v1.Code -eq 0 -and $scan.Code -eq 0 -and $null -ne $legacy.Json -and $null -ne $v1.Json -and $null -ne $scan.Json -and (Same-Seq $q.Ref.Json.hits $legacy.Json.hits) -and (Same-Seq $q.Ref.Json.hits $v1.Json.hits) -and (Same-Seq $q.Ref.Json.hits $scan.Json.hits) -and (Same-Seq $q.Ref.Json.offsets $legacy.Json.offsets) -and (Same-Seq $q.Ref.Json.offsets $v1.Json.offsets) -and (Same-Seq $q.Ref.Json.offsets $scan.Json.offsets))
        $qOk = ($qOk -and $legacy.Json.source -eq 'legacy' -and $legacy.Json.status -eq 'ok' -and $v1.Json.source -eq 'v1' -and $v1.Json.status -eq 'ok' -and $scan.Json.source -eq 'scan' -and $scan.Json.status -eq 'degraded')
    }
    Check 'J05 index parity: auto/v1/legacy/scan agree on hits and offsets; scan reports degraded' $qOk

    # 2. SQL over the same store and indexes (CLI consumer), plus degraded notice.
    $stmt = "SELECT id FROM nodes WHERE MATCH('linktoken')"
    $sqlAuto = Invoke-Cli @('sql', $store, $stmt, '--backend', 'auto')
    $sqlV1 = Invoke-Cli @('sql', $store, $stmt, '--backend', 'v1')
    $sqlLegacy = Invoke-Cli @('sql', $store, $stmt, '--backend', 'legacy')
    $sqlScan = Invoke-Cli @('sql', $store, $stmt, '--backend', 'scan')
    $sqlRows = @($sqlAuto.Json | ForEach-Object { [string]$_.id } | Sort-Object)
    $sqlAllOk = ($sqlAuto.Code -eq 0 -and $sqlV1.Code -eq 0 -and $sqlLegacy.Code -eq 0 -and $sqlScan.Code -eq 0 -and @($sqlAuto.Json).Count -eq 1 -and $sqlRows.Count -eq 1 -and $sqlRows[0] -eq 'd0' -and @($sqlV1.Json).Count -eq 1 -and @($sqlLegacy.Json).Count -eq 1 -and @($sqlScan.Json).Count -eq 1)
    Check 'J05 SQL MATCH linktoken returns d0 from auto/v1/legacy/scan' $sqlAllOk
    Check 'J05 SQL indexed backends emit no degraded notice; scan emits the degraded notice' ($sqlAuto.Err -eq '' -and $sqlV1.Err -eq '' -and $sqlLegacy.Err -eq '' -and $sqlScan.Err -match 'degraded:' -and $sqlScan.Err -match 'scan')

    # 3. Cross-environment mount: copy only the generation dir + nodes; bind by identity.
    $other = Join-Path $root 'other-store'
    New-Item -ItemType Directory -Force -Path $other | Out-Null
    Copy-Item -LiteralPath (Join-Path $store 'nodes.jsonl') -Destination (Join-Path $other 'nodes.jsonl') -Force
    $genDir = Get-ChildItem -LiteralPath (Join-Path $store 'index\textv1') -Directory | Where-Object { $_.Name -like 'g-*' } | Sort-Object Name | Select-Object -Last 1
    $genName = $genDir.Name
    $ext = Join-Path $root 'external-index'
    Copy-Item -LiteralPath $genDir.FullName -Destination $ext -Recurse -Force
    $badMount = Invoke-Cli @('index', 'mount', $other, '--from', $ext, '--field', 'title')
    Check 'J05 mount with wrong expected field is rejected and names the mismatch' ($badMount.Code -ne 0 -and ($badMount.Err + $badMount.Text) -match 'mismatch')
    $st0 = Invoke-Cli @('index', 'status', $other)
    Check 'J05 rejected mount leaves the target with no index' ($st0.Code -eq 0 -and $null -ne $st0.Json -and $st0.Json.state -eq 'no_index' -and $st0.Json.registry.registry -eq $false)
    $goodMount = Invoke-Cli @('index', 'mount', $other, '--from', $ext)
    Check 'J05 cross-environment mount binds the copied index by identity' ($goodMount.Code -eq 0 -and $null -ne $goodMount.Json -and $goodMount.Json.mounted -eq $true -and $goodMount.Json.binding.identity_sha256 -eq $build.identity_sha256 -and (Test-Path -LiteralPath (Join-Path $other 'index\textv1\g-0001\manifest.json')))
    $oq = Invoke-Cli @('index', 'query', $other, 'linktoken', '--mode', 'and', '--source', 'auto')
    Check 'J05 mounted copy answers from v1 with the same hit' ($oq.Code -eq 0 -and $null -ne $oq.Json -and $oq.Json.source -eq 'v1' -and $oq.Json.status -eq 'ok' -and (Same-Seq $oq.Json.hits @(0)))

    # 4. Tampered index copy: deep verify must fail; auto falls back to legacy,
    #    forced v1 falls back to scan; results still agree (no silent empty set).
    $it = Join-Path $root 'index-tamper'
    Copy-Item -LiteralPath $store -Destination $it -Recurse -Force
    $hvol = Get-ChildItem -LiteralPath (Join-Path $it (Join-Path 'index\textv1' $genName)) -Filter '*.hidx' -File | Select-Object -First 1
    if ($null -ne $hvol -and $hvol.Length -gt 80) {
        $hb = [System.IO.File]::ReadAllBytes($hvol.FullName)
        $hb[64] = $hb[64] -bxor 0x40
        [System.IO.File]::WriteAllBytes($hvol.FullName, $hb)
    }
    $iv = Invoke-Cli @('index', 'verify', $it, '--deep')
    Check 'J05 tampered index segment is rejected by verify --deep' ($null -ne $hvol -and $hvol.Length -gt 80 -and $iv.Code -ne 0 -and $iv.Code -lt 1000)
    $ia = Invoke-Cli @('index', 'query', $it, 'linktoken', '--mode', 'and', '--source', 'auto')
    $iv1 = Invoke-Cli @('index', 'query', $it, 'linktoken', '--mode', 'and', '--source', 'v1')
    Check 'J05 tampered index: auto falls back to legacy with the same hit; v1 falls back to scan (degraded)' ($ia.Code -eq 0 -and $null -ne $ia.Json -and $ia.Json.source -eq 'legacy' -and $ia.Json.status -eq 'ok' -and (Same-Seq $ia.Json.hits @(0)) -and $ia.Json.v1_state -eq 'corrupt' -and $iv1.Code -eq 0 -and $null -ne $iv1.Json -and $iv1.Json.source -eq 'scan' -and $iv1.Json.status -eq 'degraded' -and (Same-Seq $iv1.Json.hits @(0)))

    # -------------------- J02/J03/J04: history + pool -> release ------------
    $pool = Join-Path $root 'pool'
    $repo = Join-Path $root 'repo'
    $src = Join-Path $root 'src'
    $newImg = "NEWIMAGE-CURRENT-V3-a8f0`n"
    $newImgPlain = 'NEWIMAGE-CURRENT-V3-a8f0'
    $oldImg = "OLDIMAGE-EXCLUSIVE-7b2e`n"
    function Write-Version([int]$v) {
        if (-not (Test-Path -LiteralPath $src)) { New-Item -ItemType Directory -Force -Path $src | Out-Null }
        Copy-Item -LiteralPath (Join-Path $store 'nodes.jsonl') -Destination (Join-Path $src 'nodes.jsonl') -Force
        Write-Text (Join-Path $src 'notes\readme.md') "stable-readme-content`n"
        if ($v -eq 1) {
            Write-Text (Join-Path $src 'ocr\page-0001.txt') "OLDONLY alpha beta old v1`n"
            Write-Text (Join-Path $src 'images\old.bin') $oldImg
        }
        elseif ($v -eq 2) {
            Write-Text (Join-Path $src 'ocr\page-0001.txt') "OLDONLY beta v2`n"
            if (Test-Path -LiteralPath (Join-Path $src 'images\old.bin')) { Remove-Item -LiteralPath (Join-Path $src 'images\old.bin') -Force }
            Write-Text (Join-Path $src 'images\new.png') $newImg
        }
        else {
            Write-Text (Join-Path $src 'ocr\page-0001.txt') "gamma-v3 CURRENT-TEXT linktoken alpha beta`n"
            if (Test-Path -LiteralPath (Join-Path $src 'images\old.bin')) { Remove-Item -LiteralPath (Join-Path $src 'images\old.bin') -Force }
            Write-Text (Join-Path $src 'images\new.png') $newImg
            Write-Text (Join-Path $src 'compositions\album.json') ('{"order":["ocr/page-0001.txt","images/new.png"],"note":"CURRENT-COMPOSITION-b7d1"}' + "`n")
        }
    }

    $r = Invoke-Cli @('pool','init',$pool)
    Check 'J03 pool init ok' ($r.Code -eq 0)
    $r = Invoke-Cli @('history','init',$repo,'--mode','full','--repo-id','m4-link')
    Check 'J02/J03 history init full ok' ($r.Code -eq 0)
    Write-Version 1
    $r = Invoke-Cli @('history','commit',$repo,$src,'--message','M4 v1 OLD-COMMIT-V1')
    Check 'J02 commit v1 ok' ($r.Code -eq 0)
    Write-Version 2
    $r = Invoke-Cli @('history','commit',$repo,$src,'--message','M4 v2 OLD-COMMIT-V2','--pool',$pool,'--share','images/new.png')
    Check 'J03 commit v2 with shared-pool image ok' ($r.Code -eq 0)
    Write-Version 3
    $r = Invoke-Cli @('history','commit',$repo,$src,'--message','M4 v3 CURRENT','--pool',$pool,'--share','images/new.png')
    Check 'J03 commit v3 with shared-pool image ok' ($r.Code -eq 0)
    $lm = Log-Map $repo
    Check 'J03 log lists c-0001..c-0003 all recoverable (pool object classified)' ($lm.Count -eq 3 -and $lm['c-0001'] -eq 'recoverable' -and $lm['c-0002'] -eq 'recoverable' -and $lm['c-0003'] -eq 'recoverable')
    Check 'J03 shared image occupies exactly one pool blob' ((Blob-Count $pool) -eq 1)
    $rd = Invoke-Cli @('history','read',$repo,'images/new.png')
    Check 'J03 current image reads shared pool bytes' ($rd.Code -eq 0 -and $rd.Text -eq $newImgPlain)

    # Old reader + explicit retain must survive a light policy confirm.
    $holders.Add((New-Holder $repo 'c-0002' 30)) | Out-Null
    $r = Invoke-Cli @('history','retain',$repo,'c-0001')
    Check 'J03 explicit retain c-0001 ok' ($r.Code -eq 0)
    $before = Tree-Hash $repo
    $r = Invoke-Cli @('history','policy',$repo,'--mode','light')
    Check 'J03 light policy preview is read-only and non-authoritative' ($r.Code -eq 0 -and $null -ne $r.Json -and $r.Json.preview -eq $true -and $r.Json.authoritative -eq $false -and $before -eq (Tree-Hash $repo))
    $r = Invoke-Cli @('history','policy',$repo,'--mode','light','--confirm')
    $lm = Log-Map $repo
    Check 'J03 confirm with live old reader + explicit retain exits 0, deep-verified, all three remain recoverable' ($r.Code -eq 0 -and $null -ne $r.Json -and $r.Json.deep_verified -eq 1 -and $lm.Count -eq 3 -and $lm['c-0001'] -eq 'recoverable' -and $lm['c-0002'] -eq 'recoverable' -and $lm['c-0003'] -eq 'recoverable')
    Check 'J03 protected confirm deleted zero blobs/commits' ($r.Json.deleted.blobs -eq 0 -and $r.Json.deleted.commits -eq 0)
    $holdAlive = $false
    foreach ($h in $holders) { try { if (-not $h.HasExited) { $holdAlive = $true } } catch { } }
    Check 'J03 old reader process is still alive during policy and export work' $holdAlive

    # Release plan/export from the pinned current snapshot while the old reader is alive.
    $repoBefore = Tree-Hash $repo
    $plan = Invoke-Cli @('release','plan',$repo,'--edition','standalone')
    Check 'J04 standalone plan ok/complete/c-0003 with 5 entries' ($plan.Code -eq 0 -and $null -ne $plan.Json -and $plan.Json.ok -eq $true -and $plan.Json.complete -eq $true -and $plan.Json.source.commit -eq 'c-0003' -and $plan.Json.snapshot.objects -eq 5 -and $plan.Json.capabilities.search -eq $true -and $plan.Json.capabilities.image -eq $true -and $plan.Json.capabilities.composition -eq $true)
    Check 'J04 plan is read-only on the source repo' ((Tree-Hash $repo) -eq $repoBefore)
    $rel = Join-Path $root 'release'
    $exp = Invoke-Cli @('release','export',$repo,$rel,'--edition','standalone','--name','m4-link','--version','1.0.0')
    Check 'J04 standalone export published c-0003, complete' ($exp.Code -eq 0 -and $null -ne $exp.Json -and $exp.Json.published -eq $true -and $exp.Json.source.commit -eq 'c-0003' -and $exp.Json.complete -eq $true -and $exp.Json.standalone -eq $true)
    $ver = Invoke-Cli @('release','verify',$rel,'--deep')
    Check 'J04 deep release verify ok (5 entries, no external/missing)' ($ver.Code -eq 0 -and $null -ne $ver.Json -and $ver.Json.ok -eq $true -and $ver.Json.complete -eq $true -and $ver.Json.snapshot.objects -eq 5 -and $ver.Json.snapshot.external_objects -eq 0 -and $ver.Json.snapshot.missing_objects -eq 0)
    $relBefore = Tree-Hash $rel
    $scanHits = @()
    foreach ($f in (Get-ChildItem -LiteralPath $rel -Recurse -File -ErrorAction SilentlyContinue)) {
        $rrel = $f.FullName.Substring($rel.Length).Replace('\','/')
        if ($rrel -match 'old\.bin') { $scanHits += ('path:' + $rrel) }
        $bytes = [System.IO.File]::ReadAllBytes($f.FullName)
        $text = [System.Text.Encoding]::GetEncoding(28591).GetString($bytes)
        foreach ($m in @('OLDONLY','OLDIMAGE','OLD-COMMIT-V1','OLD-COMMIT-V2','.holorepo')) { if ($text.Contains($m)) { $scanHits += ($rrel + ':' + $m) } }
    }
    Check 'J04 physical release scan finds no old/deleted/decoy markers or .holorepo' ($scanHits.Count -eq 0 -and -not (Test-Path -LiteralPath (Join-Path $rel '.holorepo')))

    # Cross-layer linkage: the same token is found by the new index, SQL and release search.
    $rs = Invoke-Cli @('release','search',$rel,'linktoken')
    Check 'J05/J04 cross-layer: release search finds linktoken once (as index/SQL find d0)' ($rs.Code -eq 0 -and $null -ne $rs.Json -and $rs.Json.complete -eq $true -and $rs.Json.hits.Count -eq 1 -and $qToken.Json.count -eq 1 -and $sqlRows.Count -eq 1)
    $outTxt = Join-Path $root 'release-text.out'
    $null = Invoke-Cli @('release','read',$rel,'ocr/page-0001.txt','--out',$outTxt)
    Check 'J04 release read returns current v3 OCR text (not old markers)' ((Read-Text $outTxt) -eq "gamma-v3 CURRENT-TEXT linktoken alpha beta`n")

    # Cold / offline / no-shared-pool replay: copy the release, detach repo and pool.
    $coldParent = Join-Path $root 'cold'
    New-Item -ItemType Directory -Force -Path $coldParent | Out-Null
    $cold = Join-Path $coldParent 'only-release'
    Copy-Item -LiteralPath $rel -Destination $cold -Recurse -Force
    Rename-Item -LiteralPath $repo -NewName 'repo.detached'
    Rename-Item -LiteralPath $pool -NewName 'pool.detached'
    $cv = Invoke-Cli @('release','verify',$cold,'--deep')
    $cs = Invoke-Cli @('release','search',$cold,'linktoken')
    $co = Invoke-Cli @('release','read',$cold,'ocr/page-0001.txt','--out',(Join-Path $coldParent 'text.out'))
    $ci = Invoke-Cli @('release','read',$cold,'images/new.png','--out',(Join-Path $coldParent 'image.out'))
    $cc = Invoke-Cli @('release','read',$cold,'compositions/album.json','--out',(Join-Path $coldParent 'composition.out'))
    $coldOk = ($cv.Code -eq 0 -and $null -ne $cv.Json -and $cv.Json.ok -eq $true -and $cs.Code -eq 0 -and $null -ne $cs.Json -and $cs.Json.hits.Count -eq 1 -and $co.Code -eq 0 -and $ci.Code -eq 0 -and $cc.Code -eq 0)
    Check 'J04 cold/offline replay: detached release deep-verifies, searches and reads text/image/composition with source repo and shared pool absent' $coldOk
    Check 'J04 cold replay returned exact current bytes and left the cold copy unchanged' ((Read-Text (Join-Path $coldParent 'text.out')) -eq "gamma-v3 CURRENT-TEXT linktoken alpha beta`n" -and (Read-Text (Join-Path $coldParent 'image.out')) -eq $newImg -and (Read-Text (Join-Path $coldParent 'composition.out')) -match '"order":\["ocr/page-0001\.txt","images/new\.png"\]' -and (Tree-Hash $cold) -eq $relBefore)
    Rename-Item -LiteralPath (Join-Path $root 'repo.detached') -NewName 'repo'
    Rename-Item -LiteralPath (Join-Path $root 'pool.detached') -NewName 'pool'
    Check 'J04 source repo state unchanged by policy + exports + detach cycle' ((Tree-Hash $repo) -eq $repoBefore)

    # Tamper negatives on release copies (T36/T50/T41 + byte flip + bad format).
    $tam = Join-Path $root 'tamper-part'
    Copy-Item -LiteralPath $rel -Destination $tam -Recurse -Force
    $chunk = Get-ChildItem -LiteralPath (Join-Path $tam 'volumes') -Filter '*.chunk' -File | Select-Object -First 1
    $cb = [System.IO.File]::ReadAllBytes($chunk.FullName); $cb[$cb.Length - 1] = $cb[$cb.Length - 1] -bxor 1; [System.IO.File]::WriteAllBytes($chunk.FullName, $cb)
    $tv = Invoke-Cli @('release','verify',$tam,'--deep')
    Check 'J04 tampered part byte is rejected by verify --deep' ($tv.Code -ne 0 -and $tv.Code -lt 1000)
    $t36 = Join-Path $root 'tamper-volumes-file'
    Copy-Item -LiteralPath $rel -Destination $t36 -Recurse -Force
    Remove-Item -LiteralPath (Join-Path $t36 'volumes') -Recurse -Force
    Write-Text (Join-Path $t36 'volumes') "not-a-directory`n"
    $tv36 = Invoke-Cli @('release','verify',$t36,'--deep')
    Check 'T36 populated release (volumes replaced by a file) is rejected as UNTRUSTED (exit 16)' ($tv36.Code -eq 16)
    $t36i = Join-Path $root 'tamper-index-file'
    Copy-Item -LiteralPath $rel -Destination $t36i -Recurse -Force
    Remove-Item -LiteralPath (Join-Path $t36i 'index') -Recurse -Force
    Write-Text (Join-Path $t36i 'index') "not-a-directory`n"
    $tv36i = Invoke-Cli @('release','verify',$t36i,'--deep')
    Check 'T36 populated release (index replaced by a file) is rejected as UNTRUSTED (exit 16)' ($tv36i.Code -eq 16)
    $t50 = Join-Path $root 'tamper-warnings'
    Copy-Item -LiteralPath $rel -Destination $t50 -Recurse -Force
    $js = Read-Text (Join-Path $t50 'release.json')
    $fixedWarn = 'user files may embed their own history; repository export cannot remove it'
    Write-Text (Join-Path $t50 'release.json') ($js.Replace(('"warnings":["' + $fixedWarn + '"]'), ('"warnings":["' + $fixedWarn + '",123]')))
    $tv50 = Invoke-Cli @('release','verify',$t50,'--deep')
    Check 'T50 non-string warnings element is rejected as UNTRUSTED (exit 16)' ($tv50.Code -eq 16)
    $t41 = Join-Path $root 'tamper-missing-volumes'
    Copy-Item -LiteralPath $rel -Destination $t41 -Recurse -Force
    Remove-Item -LiteralPath (Join-Path $t41 'volumes') -Recurse -Force
    $tv41 = Invoke-Cli @('release','verify',$t41,'--deep')
    Check 'T41 missing empty volumes/ dir is rejected as OFFLINE (exit 14)' ($tv41.Code -eq 14)
    Check 'J04 original release untouched by tamper copies' ((Invoke-Cli @('release','verify',$rel,'--deep')).Code -eq 0 -and (Tree-Hash $rel) -eq $relBefore)

    # T36/T41 on a true 0-included reference release (empty volumes/ structure):
    # export a one-file repo whose only entry is shared in a pool. Replacing
    # either structural name with a regular file must be UNTRUSTED (16) for the
    # volumes and index cases (type precheck before pin reads); removing either
    # required directory must be OFFLINE (14).
    $mrepo = Join-Path $root 'mini-repo'; $msrc = Join-Path $root 'mini-src'
    $mpool = Join-Path $root 'mini-pool'; $mrel = Join-Path $root 'mini-ref'
    $null = Invoke-Cli @('pool','init',$mpool)
    $null = Invoke-Cli @('history','init',$mrepo,'--mode','full','--repo-id','m4-mini')
    Write-Text (Join-Path $msrc 'only.bin') "ONLY-SHARED-BYTES`n"
    $mc = Invoke-Cli @('history','commit',$mrepo,$msrc,'--message','mini v1','--pool',$mpool,'--share','only.bin')
    $me = Invoke-Cli @('release','export',$mrepo,$mrel,'--edition','reference','--name','m4-mini','--version','1.0.0')
    $mv = Invoke-Cli @('release','verify',$mrel,'--deep')
    Check 'hardening fixture: 0-included reference release exports and verifies (complete=false)' ($mc.Code -eq 0 -and $me.Code -eq 0 -and $null -ne $me.Json -and $me.Json.published -eq $true -and $me.Json.snapshot.included_objects -eq 0 -and $me.Json.complete -eq $false -and $me.Json.standalone -eq $false -and $mv.Code -eq 0 -and $null -ne $mv.Json -and $mv.Json.ok -eq $true -and $mv.Json.complete -eq $false)
    $m36 = Join-Path $root 'mini-t36'
    Copy-Item -LiteralPath $mrel -Destination $m36 -Recurse -Force
    Remove-Item -LiteralPath (Join-Path $m36 'volumes') -Recurse -Force
    Write-Text (Join-Path $m36 'volumes') "not-a-directory`n"
    $m36r = Invoke-Cli @('release','verify',$m36,'--deep')
    Check 'T36 file named volumes on 0-included reference release is rejected as UNTRUSTED (exit 16)' ($m36r.Code -eq 16)
    $m36i = Join-Path $root 'mini-t36i'
    Copy-Item -LiteralPath $mrel -Destination $m36i -Recurse -Force
    Remove-Item -LiteralPath (Join-Path $m36i 'index') -Recurse -Force
    Write-Text (Join-Path $m36i 'index') "not-a-directory`n"
    $m36ir = Invoke-Cli @('release','verify',$m36i,'--deep')
    Check 'T36 file named index on 0-included reference release is rejected as UNTRUSTED (exit 16)' ($m36ir.Code -eq 16)
    $m41v = Join-Path $root 'mini-t41v'
    Copy-Item -LiteralPath $mrel -Destination $m41v -Recurse -Force
    Remove-Item -LiteralPath (Join-Path $m41v 'volumes') -Recurse -Force
    $m41vr = Invoke-Cli @('release','verify',$m41v,'--deep')
    Check 'T41 missing empty volumes/ dir on 0-included reference release is rejected as OFFLINE (exit 14)' ($m41vr.Code -eq 14)
    $m41i = Join-Path $root 'mini-t41i'
    Copy-Item -LiteralPath $mrel -Destination $m41i -Recurse -Force
    Remove-Item -LiteralPath (Join-Path $m41i 'index') -Recurse -Force
    $m41ir = Invoke-Cli @('release','verify',$m41i,'--deep')
    Check 'T41 missing index/ dir on 0-included reference release is rejected as OFFLINE (exit 14)' ($m41ir.Code -eq 14)

    # Missing current history volume blocks standalone export; unrelated old volume does not.
    $volsDir = Join-Path $repo '.holorepo\volumes'
    $v3 = Join-Path $volsDir 'vol-0003'
    $v3off = Join-Path $volsDir 'vol-0003.off'
    if (Test-Path -LiteralPath $v3) { Rename-Item -LiteralPath $v3 -NewName 'vol-0003.off' }
    $pMiss = Invoke-Cli @('release','plan',$repo,'--edition','standalone')
    $eMiss = Invoke-Cli @('release','export',$repo,(Join-Path $root 'release-missing'),'--edition','standalone','--name','m4-miss','--version','1.0.0')
    Check 'J04 missing current history volume => plan incomplete, standalone export exit 17, nothing published' ($pMiss.Code -eq 0 -and $null -ne $pMiss.Json -and $pMiss.Json.complete -eq $false -and $eMiss.Code -eq 17 -and -not (Test-Path -LiteralPath (Join-Path $root 'release-missing')))
    if (Test-Path -LiteralPath $v3off) { Rename-Item -LiteralPath $v3off -NewName 'vol-0003' }
    $v2 = Join-Path $volsDir 'vol-0002'
    $v2off = Join-Path $volsDir 'vol-0002.off'
    $unrelated = $false
    if (Test-Path -LiteralPath $v2) {
        Rename-Item -LiteralPath $v2 -NewName 'vol-0002.off'
        $pUnrel = Invoke-Cli @('release','plan',$repo,'--edition','standalone')
        $unrelated = ($pUnrel.Code -eq 0 -and $null -ne $pUnrel.Json -and $pUnrel.Json.complete -eq $true)
        Rename-Item -LiteralPath $v2off -NewName 'vol-0002'
    }
    Check 'J04 missing history-unrelated old volume does not block the standalone plan' $unrelated

    # Release old reader, unretain, hide old commits, GC, and reclaim the pool:
    # the still-referenced shared image must survive until the last reference goes.
    Stop-Holders $holders.ToArray() $repo
    $r = Invoke-Cli @('history','unretain',$repo,'c-0001')
    Check 'J03 unretain c-0001 ok after the old reader released' ($r.Code -eq 0)
    $r = Invoke-Cli @('history','policy',$repo,'--mode','none','--confirm')
    Check 'J03 none-mode policy confirm after protections released exits 0' ($r.Code -eq 0)
    $oldRead = Invoke-Cli @('history','read',$repo,'ocr/page-0001.txt','--commit','c-0001')
    Check 'J03 old commit is hidden after none (read exit 22)' ($oldRead.Code -eq 22)
    $g = Invoke-Cli @('history','gc',$repo,'--confirm')
    Check 'J03 gc confirm exits 0 without deleting shared pool bytes' ($g.Code -eq 0 -and (Blob-Count $pool) -eq 1)
    $pr = Invoke-Cli @('pool','reclaim',$pool,'--confirm')
    Check 'J03 pool reclaim keeps the blob still referenced by c-0003 (exit 0, deleted 0, 1 blob)' ($pr.Code -eq 0 -and $null -ne $pr.Json -and $pr.Json.deleted.Count -eq 0 -and (Blob-Count $pool) -eq 1)
    $rd3 = Invoke-Cli @('history','read',$repo,'images/new.png')
    Check 'J03 current commit still reads its shared image after gc + reclaim' ($rd3.Code -eq 0 -and $rd3.Text -eq $newImgPlain)

    Write-Host ("m4-integration: {0} checks, {1} failure(s)" -f $checks, $failed)
    if ($failed -ne 0) { exit 1 }
    Write-Host 'm4-integration: ok'
    exit 0
}
finally {
    try {
        foreach ($p in $holders) { try { if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } } catch { } }
    }
    catch { }
    if (-not $KeepWork) { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    elseif (Test-Path -LiteralPath $root) { Write-Host ("INFO workdir={0}" -f $root) }
}
