# SPDX-License-Identifier: Apache-2.0
#
# Isolated gate tests for check-contract.ps1 and the single component build
# manifest:
#   - untouched copy passes check-contract;
#   - restoring a private component enumeration in core or cli is rejected;
#   - registering one probe source only in components-base makes both consumers
#     link it (verified with nm);
#   - a duplicated component source in the manifest is rejected by the
#     components-base build configuration;
#   - a missing manifest makes core and cli fail explicitly, without using an
#     old build cache.
#
# Run from any shell (both Windows PowerShell 5.1 and pwsh 7 are supported):
#   powershell.exe -NoProfile -File repos/holotheca-dev/scripts/test-check-contract.ps1 -WorkRoot .work/m45/WP07/attempt-1/f05-gate-ps51
#   pwsh.exe -NoProfile -File repos/holotheca-dev/scripts/test-check-contract.ps1 -WorkRoot .work/m45/WP07/attempt-1/f05-gate-pwsh7
param(
    [string]$WorkRoot = '',
    [string]$SourceRoot = '',
    [string]$Zig = '',
    [string]$Nm = '',
    [string]$ObjDump = ''
)
$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($SourceRoot)) {
    $SourceRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
}
$sourceRepos = [System.IO.Path]::GetFullPath($SourceRoot)
if (-not (Test-Path -LiteralPath (Join-Path $sourceRepos 'holotheca-components-base\build-manifest.json') -PathType Leaf)) {
    throw "Source repos do not contain holotheca-components-base/build-manifest.json: $sourceRepos"
}
if ([string]::IsNullOrWhiteSpace($WorkRoot)) {
    $WorkRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('holotheca-contract-' + [guid]::NewGuid().ToString('N'))
}
$WorkRoot = [System.IO.Path]::GetFullPath($WorkRoot)
if (Test-Path -LiteralPath $WorkRoot) {
    if (@(Get-ChildItem -LiteralPath $WorkRoot -Force).Count -ne 0) {
        throw "WorkRoot must be a new or empty directory: $WorkRoot"
    }
}
else {
    $null = New-Item -ItemType Directory -Path $WorkRoot -Force
}
$logDir = Join-Path $WorkRoot 'logs'
$isoRepos = Join-Path $WorkRoot 'repos'
$backupDir = Join-Path $WorkRoot 'backup'
$null = New-Item -ItemType Directory -Path $logDir, $isoRepos, $backupDir -Force

if ([string]::IsNullOrWhiteSpace($Zig)) {
    $zigCmd = Get-Command zig -ErrorAction SilentlyContinue
    if ($null -eq $zigCmd) { throw 'zig was not found on PATH; pass -Zig <path-to-zig.exe>' }
    $Zig = $zigCmd.Source
}
if ([string]::IsNullOrWhiteSpace($Nm)) {
    $nmCmd = Get-Command nm -ErrorAction SilentlyContinue
    if ($null -eq $nmCmd) { throw 'nm was not found on PATH; pass -Nm <path-to-nm.exe>' }
    $Nm = $nmCmd.Source
}
if ([string]::IsNullOrWhiteSpace($ObjDump)) {
    $objdumpCmd = Get-Command objdump -ErrorAction SilentlyContinue
    if ($null -eq $objdumpCmd) { throw 'objdump was not found on PATH; pass -ObjDump <path-to-objdump.exe>' }
    $ObjDump = $objdumpCmd.Source
}
$shellExe = (Get-Process -Id $PID).Path
$isPwsh7 = $PSVersionTable.PSVersion.Major -ge 6
$shellLabel = if ($isPwsh7) { 'pwsh7' } else { 'ps51' }
$checks = 0
$script:commands = New-Object System.Collections.Generic.List[string]

function Quote-WindowsArgument([string]$Argument) {
    if ($Argument.Length -gt 0 -and $Argument -notmatch '[\s"]') { return $Argument }
    $out = New-Object System.Text.StringBuilder
    [void]$out.Append('"')
    $backslashes = 0
    foreach ($ch in $Argument.ToCharArray()) {
        if ($ch -eq '\') {
            $backslashes++
        }
        elseif ($ch -eq '"') {
            [void]$out.Append((-join ('\' * ($backslashes * 2 + 1))))
            [void]$out.Append('"')
            $backslashes = 0
        }
        else {
            if ($backslashes -gt 0) { [void]$out.Append((-join ('\' * $backslashes))) }
            [void]$out.Append($ch)
            $backslashes = 0
        }
    }
    if ($backslashes -gt 0) { [void]$out.Append((-join ('\' * ($backslashes * 2)))) }
    [void]$out.Append('"')
    return $out.ToString()
}
function Write-CommandLine([string[]]$Arguments) {
    return (($Arguments | ForEach-Object { Quote-WindowsArgument $_ }) -join ' ')
}
function Invoke-Captured {
    param(
        [string]$Label,
        [string]$Exe,
        [string[]]$Arguments,
        [string]$WorkDir = ''
    )
    $log = Join-Path $logDir ($Label + '.log')
    $line = ('[' + $Label + '] cwd=' + $WorkDir + ' ' + $Exe + ' ' + (Write-CommandLine $Arguments))
    $script:commands.Add($line)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.Arguments = Write-CommandLine $Arguments
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    if (-not [string]::IsNullOrWhiteSpace($WorkDir)) { $psi.WorkingDirectory = $WorkDir }
    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $psi
    if (-not $process.Start()) { throw "could not start $Exe" }
    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()
    $process.WaitForExit()
    $code = $process.ExitCode
    $stdout = $stdoutTask.Result
    $stderr = $stderrTask.Result
    $body = $stdout
    if ($stderr.Length -gt 0) {
        if ($body.Length -gt 0 -and -not $body.EndsWith("`n")) { $body += "`n" }
        $body += $stderr
    }
    if ($body.Length -gt 0 -and -not $body.EndsWith("`n")) { $body += "`n" }
    $body += ("[exit={0}]" -f $code) + "`n"
    [System.IO.File]::WriteAllText($log, $body, (New-Object System.Text.UTF8Encoding($false)))
    return $code
}
function Require {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
    $script:checks++
    Write-Host ("PASS {0}" -f $Message)
}
function Run-CheckContract([string]$Label) {
    $script = Join-Path $isoRepos 'holotheca-dev\scripts\check-contract.ps1'
    return Invoke-Captured -Label $Label -Exe $shellExe -Arguments @('-NoProfile', '-File', $script, '-ReposRoot', $isoRepos)
}

Write-Host ("shell={0} zig={1} nm={2}" -f $PSVersionTable.PSVersion.ToString(), $Zig, $Nm)
Write-Host ("work={0}" -f $WorkRoot)

# Copy only source inputs needed by the contract and the two consumers.  Exclude
# all build caches so the probe and missing-manifest cases cannot reuse them.
$repoNames = @(
    'holotheca-components-base', 'holotheca-core', 'holotheca-cli',
    'holotheca-spec', 'holotheca-platform', 'holotheca-sdk',
    'holotheca-dev', 'holotheca-driver-paged', 'holotheca-driver-dir',
    'holotheca-driver-table', 'holotheca-query-text', 'holotheca-query-align'
)
foreach ($repo in $repoNames) {
    $src = Join-Path $sourceRepos $repo
    if (-not (Test-Path -LiteralPath $src -PathType Container)) { throw "source repo is missing: $src" }
    $dst = Join-Path $isoRepos $repo
    & robocopy $src $dst /E /XD .git .zig-cache zig-out /NFL /NDL /NJH /NJS /NP | Out-Null
    if ($LASTEXITCODE -ge 8) { throw ("robocopy failed for {0}: exit {1}" -f $repo, $LASTEXITCODE) }
}
$null = New-Item -ItemType Directory -Path (Join-Path $isoRepos 'holotheca-components-base\src') -Force

$checkScript = Join-Path $isoRepos 'holotheca-dev\scripts\check-contract.ps1'
$coreBuild = Join-Path $isoRepos 'holotheca-core\build.zig'
$cliBuild = Join-Path $isoRepos 'holotheca-cli\build.zig'
$manifest = Join-Path $isoRepos 'holotheca-components-base\build-manifest.json'

# 1. Untouched copy passes all original ABI/plugin/SDK checks plus the new
#    single-source checks.
$code = Run-CheckContract 'valid-contract'
$validLog = Get-Content -LiteralPath (Join-Path $logDir 'valid-contract.log') -Raw -Encoding UTF8
Require ($code -eq 0) 'untouched isolated copy passes check-contract'
Require ($validLog -match 'core consumes the component manifest; no private component enumeration') 'core is proven to consume the manifest'
Require ($validLog -match 'cli consumes the component manifest; no private component enumeration') 'cli is proven to consume the manifest'
Require ($validLog -match 'component manifest \(.*sources') 'component manifest summary is present'
Require ($validLog -match 'abi 4 \(repos.yaml and spec header agree\)') 'ABI check is retained'

# 2. Restoring a private component enumeration in either consumer is rejected.
foreach ($consumer in @(
    @{ Name = 'core'; Path = $coreBuild },
    @{ Name = 'cli';  Path = $cliBuild }
)) {
    $backup = Join-Path $backupDir ($consumer.Name + '-build.zig.backup')
    Copy-Item -LiteralPath $consumer.Path -Destination $backup -Force
    $snippet = "`nconst wp07_private_enumeration = &.{ `"src/json.c`", `"src/sha256.c`" };`n"
    [System.IO.File]::AppendAllText($consumer.Path, $snippet, (New-Object System.Text.UTF8Encoding($false)))
    $label = 'private-' + $consumer.Name
    $code = Run-CheckContract $label
    $text = Get-Content -LiteralPath (Join-Path $logDir ($label + '.log')) -Raw -Encoding UTF8
    Copy-Item -LiteralPath $backup -Destination $consumer.Path -Force
    Require ($code -eq 1) ("restored private enumeration in {0} is rejected" -f $consumer.Name)
    Require ($text -match ("{0} privately enumerates component inputs" -f $consumer.Name)) ("private enumeration diagnostic names {0}" -f $consumer.Name)
}
$code = Run-CheckContract 'restored-after-private'
Require ($code -eq 0) 'check-contract passes again after restoring both consumer build files'

# 3. Warm isolated caches first, then prove manifest changes invalidate cached
#    build configuration (not merely fresh-cache builds).
$code = Invoke-Captured -Label 'warm-components-build' -Exe $Zig -WorkDir (Join-Path $isoRepos 'holotheca-components-base') -Arguments @(
    'build', '--summary', 'all', '--cache-dir', (Join-Path $WorkRoot 'warm\components\local'), '--prefix', (Join-Path $WorkRoot 'warm\components\out')
)
Require ($code -eq 0) 'components-base warm build succeeds before cache invalidation checks'
$warmCoreCache = Join-Path $WorkRoot 'warm\core\local'
$warmCoreOut = Join-Path $WorkRoot 'warm\core\out'
$code = Invoke-Captured -Label 'warm-core-build' -Exe $Zig -WorkDir (Join-Path $isoRepos 'holotheca-core') -Arguments @(
    'build', '--summary', 'all', '--cache-dir', $warmCoreCache, '--prefix', $warmCoreOut
)
Require ($code -eq 0) 'isolated core warm build succeeds before cache invalidation checks'
$warmCliCache = Join-Path $WorkRoot 'warm\cli\local'
$warmCliOut = Join-Path $WorkRoot 'warm\cli\out'
$code = Invoke-Captured -Label 'warm-cli-build' -Exe $Zig -WorkDir (Join-Path $isoRepos 'holotheca-cli') -Arguments @(
    'build', '--summary', 'all', '--cache-dir', $warmCliCache, '--prefix', $warmCliOut
)
Require ($code -eq 0) 'isolated CLI warm build succeeds before cache invalidation checks'

# A duplicate manifest entry must be rejected by a warm components cache too.
$manifestBackup = Join-Path $backupDir 'build-manifest.json.original'
Copy-Item -LiteralPath $manifest -Destination $manifestBackup -Force
$originalText = [System.IO.File]::ReadAllText($manifest)
$duplicateText = $originalText.Replace('"src/json.c"', '"src/json.c", "src/json.c"')
if ($duplicateText -eq $originalText) { throw 'test setup could not find the first source entry in the manifest' }
[System.IO.File]::WriteAllText($manifest, $duplicateText, (New-Object System.Text.UTF8Encoding($false)))
$code = Invoke-Captured -Label 'duplicate-manifest-components' -Exe $Zig -WorkDir (Join-Path $isoRepos 'holotheca-components-base') -Arguments @(
    'build', '-l', '--cache-dir', (Join-Path $WorkRoot 'warm\components\local'), '--prefix', (Join-Path $WorkRoot 'warm\components\out')
)
$text = Get-Content -LiteralPath (Join-Path $logDir 'duplicate-manifest-components.log') -Raw -Encoding UTF8
[System.IO.File]::WriteAllText($manifest, $originalText, (New-Object System.Text.UTF8Encoding($false)))
Require ($code -ne 0) 'components-base rejects a duplicated manifest source at configure time'
Require ($text -match 'DuplicateEntry') 'duplicate manifest failure names DuplicateEntry'

# 4. Register one probe source only in components-base; both consumers link it.
$probeSource = Join-Path $isoRepos 'holotheca-components-base\src\wp07_probe.c'
$probeC = @(
    '/* SPDX-License-Identifier: Apache-2.0 */',
    '/* WP07 F05 probe: registered only in the component manifest. */',
    '#if defined(_WIN32)',
    '#define WP07_PROBE_EXPORT __declspec(dllexport)',
    '#else',
    '#define WP07_PROBE_EXPORT __attribute__((visibility("default")))',
    '#endif',
    'WP07_PROBE_EXPORT int holo_wp07_build_probe(void) { return 0x5707; }',
    ''
) -join "`n"
[System.IO.File]::WriteAllText($probeSource, $probeC, (New-Object System.Text.UTF8Encoding($false)))
$probeText = $originalText.Replace('"src/index_merge.c"', '"src/index_merge.c", "src/wp07_probe.c"')
if ($probeText -eq $originalText) { throw 'test setup could not append the probe to the manifest' }
[System.IO.File]::WriteAllText($manifest, $probeText, (New-Object System.Text.UTF8Encoding($false)))
$code = Run-CheckContract 'probe-contract'
Require ($code -eq 0) 'probe registered only in components manifest passes check-contract'

$probeCoreArgs = @('build', '--summary', 'all', '--cache-dir', $warmCoreCache, '--prefix', $warmCoreOut)
$code = Invoke-Captured -Label 'probe-core-build' -Exe $Zig -WorkDir (Join-Path $isoRepos 'holotheca-core') -Arguments $probeCoreArgs
Require ($code -eq 0) 'isolated core warm rebuild succeeds after adding the single-source probe'
$coreOut = $warmCoreOut
$coreArtifacts = @(Get-ChildItem -LiteralPath $coreOut -Recurse -File | Where-Object { $_.Name -match '^(lib)?core\.(a|lib)$' })
if ($coreArtifacts.Count -eq 0) { throw "could not find built core library under $coreOut" }
$coreLib = $coreArtifacts[0].FullName

$probeCliArgs = @('build', '--summary', 'all', '--cache-dir', $warmCliCache, '--prefix', $warmCliOut)
$code = Invoke-Captured -Label 'probe-cli-build' -Exe $Zig -WorkDir (Join-Path $isoRepos 'holotheca-cli') -Arguments $probeCliArgs
Require ($code -eq 0) 'isolated CLI warm rebuild succeeds after adding the single-source probe'
$cliExe = Join-Path $warmCliOut 'bin\holotheca.exe'
if (-not (Test-Path -LiteralPath $cliExe -PathType Leaf)) { throw "CLI executable was not produced at $cliExe" }

$code = Invoke-Captured -Label 'probe-core-nm' -Exe $Nm -Arguments @('-g', '--defined-only', $coreLib)
$coreSymbols = Get-Content -LiteralPath (Join-Path $logDir 'probe-core-nm.log') -Raw -Encoding UTF8
Require ($code -eq 0 -and $coreSymbols -match '\bholo_wp07_build_probe\b') 'core exported the probe symbol registered in components-base'
$code = Invoke-Captured -Label 'probe-cli-objdump' -Exe $ObjDump -Arguments @('-p', $cliExe)
$cliExports = Get-Content -LiteralPath (Join-Path $logDir 'probe-cli-objdump.log') -Raw -Encoding UTF8
Require ($code -eq 0 -and $cliExports -match '\bholo_wp07_build_probe\b') 'CLI linked the probe symbol registered in components-base'

# 5. Missing manifest fails explicitly for both consumers even with warm caches
#    and previously successful prefixes, so stale configuration cannot mask it.
Remove-Item -LiteralPath $manifest -Force
foreach ($consumer in @(
    @{ Name = 'core'; Dir = (Join-Path $isoRepos 'holotheca-core'); Cache = $warmCoreCache; Out = $warmCoreOut },
    @{ Name = 'cli';  Dir = (Join-Path $isoRepos 'holotheca-cli'); Cache = $warmCliCache; Out = $warmCliOut }
)) {
    $label = 'missing-manifest-' + $consumer.Name
    $args = @('build', '--cache-dir', $consumer.Cache, '--prefix', $consumer.Out)
    $code = Invoke-Captured -Label $label -Exe $Zig -WorkDir $consumer.Dir -Arguments $args
    $text = Get-Content -LiteralPath (Join-Path $logDir ($label + '.log')) -Raw -Encoding UTF8
    Require ($code -ne 0) ("{0} build fails when components build-manifest.json is missing" -f $consumer.Name)
    Require ($text -match 'build-manifest\.json') ("{0} missing-manifest diagnostic names build-manifest.json" -f $consumer.Name)
    Require ($text -match 'missing or unreadable') ("{0} missing-manifest diagnostic says missing or unreadable" -f $consumer.Name)
}
[System.IO.File]::WriteAllText($manifest, $originalText, (New-Object System.Text.UTF8Encoding($false)))

$commandsPath = Join-Path $logDir 'commands.log'
[System.IO.File]::WriteAllLines($commandsPath, $script:commands, (New-Object System.Text.UTF8Encoding($false)))
Write-Host ("contract gate test ({0}): PASS {1} checks" -f $shellLabel, $checks)
exit 0
