# SPDX-License-Identifier: Apache-2.0
# Contract gate: claims that must not drift silently.
#
#   1. repos.yaml `abi:` == HOLOTHECA_PLUGIN_ABI in the spec header.
#
#   2. The component repository's build-manifest.json is the single source for
#      the component C/Zig inputs, include paths, flags, platform additions and
#      vendored zstd set.  core and cli must consume it and must not enumerate
#      component/zstd source names privately again.  Every .c under
#      components-base/src must be registered once, and every listed input must
#      exist.  The manifest reader's duplicate-entry tests live in the
#      components-base `zig build manifest-test` entry.
#
#   3. Every plugin manifest literal declares the same ABI as the spec header.
#
#   4. No plugin repo (and not the CLI) hand-copies the contract again.
param([string]$ReposRoot = '')
$ErrorActionPreference = 'Stop'

$scriptDev = Split-Path -Parent $PSScriptRoot   # ...\repos\holotheca-dev
if ([string]::IsNullOrWhiteSpace($ReposRoot)) {
    $repos = Split-Path -Parent $scriptDev
}
else {
    $repos = [System.IO.Path]::GetFullPath($ReposRoot)
}
$dev = Join-Path $repos 'holotheca-dev'

$failed = 0
function Pass([string]$message) { Write-Host ("ok   {0}" -f $message) }
function Fail([string]$message) {
    Write-Host ("FAIL {0}" -f $message)
    $script:failed++
}
function Get-Prop($object, [string]$name) {
    if ($null -eq $object) { return $null }
    return $object.PSObject.Properties[$name]
}
function New-OrdinalSet {
    return New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
}
function Read-StringArray($object, [string]$name, [string]$label, [bool]$required) {
    $prop = Get-Prop $object $name
    if ($null -eq $prop) {
        if ($required) { Fail ("component manifest is missing {0}" -f $label) }
        return @()
    }
    if ($null -eq $prop.Value -or -not ($prop.Value -is [System.Array])) {
        Fail ("component manifest {0} is not an array" -f $label)
        return @()
    }
    $out = @()
    foreach ($item in $prop.Value) {
        if (-not ($item -is [string]) -or [string]::IsNullOrWhiteSpace([string]$item)) {
            Fail ("component manifest {0} contains a non-string or empty entry" -f $label)
        }
        else {
            $out += [string]$item
        }
    }
    return $out
}
function Test-SafeRelative([string]$path) {
    if ([string]::IsNullOrWhiteSpace($path)) { return $false }
    if ([System.IO.Path]::IsPathRooted($path)) { return $false }
    if ($path -match '(^|[\\/])\.\.([\\/]|$)') { return $false }
    if ($path -match '\\') { return $false }
    return $true
}
function Add-CheckedEntry($set, [string]$value, [string]$label) {
    if (-not $set.Add($value)) {
        Fail ("component manifest duplicates {0}: {1}" -f $label, $value)
    }
}

# --- 1. ABI claim vs spec truth -----------------------------------------
$actual = $null
$pinFile = Join-Path $dev 'repos.yaml'
if (-not (Test-Path -LiteralPath $pinFile)) {
    Fail "repos.yaml not found at $pinFile"
}
else {
    $yaml = Get-Content -LiteralPath $pinFile -Raw -Encoding UTF8
    $claimed = if ($yaml -match '(?m)^abi:\s*(\d+)') { $Matches[1] } else { $null }
    if ($null -eq $claimed) {
        Fail 'repos.yaml does not declare abi'
    }
    else {
        $headerPath = Join-Path $repos 'holotheca-spec\include\holotheca\plugin.h'
        if (-not (Test-Path -LiteralPath $headerPath)) {
            Fail "spec header not found: $headerPath"
        }
        else {
            $header = Get-Content -LiteralPath $headerPath -Raw -Encoding UTF8
            if ($header -match '#define\s+HOLOTHECA_PLUGIN_ABI\s+(\d+)u?') {
                $actual = $Matches[1]
                if ($actual -eq $claimed) {
                    Pass ("abi {0} (repos.yaml and spec header agree)" -f $actual)
                }
                else {
                    Fail ("repos.yaml says abi {0}, spec header says {1}" -f $claimed, $actual)
                }
            }
            else {
                Fail "cannot find HOLOTHECA_PLUGIN_ABI in $headerPath"
            }
        }
    }
}

# --- 2. single component build manifest and its consumers ---------------
$componentRoot = Join-Path $repos 'holotheca-components-base'
$manifestPath = Join-Path $componentRoot 'build-manifest.json'
$manifest = $null
if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
    Fail "component build manifest not found: $manifestPath"
}
else {
    try {
        $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    }
    catch {
        Fail ("component build manifest is not valid JSON: {0}" -f $_.Exception.Message)
    }
}

$componentAll = @()
$zstdAll = @()
$includeAll = @()
$flagAll = @()
$zigAll = @()
if ($null -ne $manifest) {
    $schemaProp = Get-Prop $manifest 'schema'
    if ($null -eq $schemaProp -or $schemaProp.Value -ne 1) {
        Fail 'component manifest schema must be 1'
    }
    $componentBase = @(Read-StringArray $manifest 'sources' 'sources' $true)
    $includeBase = @(Read-StringArray $manifest 'include_paths' 'include_paths' $true)
    $flagBase = @(Read-StringArray $manifest 'flags' 'flags' $true)
    $zigBase = @(Read-StringArray $manifest 'zig_objects' 'zig_objects' $true)

    $zstdProp = Get-Prop $manifest 'zstd'
    $zstdRoot = $null
    $zstdBase = @()
    if ($null -eq $zstdProp -or $null -eq $zstdProp.Value) {
        Fail 'component manifest is missing zstd'
    }
    else {
        $zstdRootProp = Get-Prop $zstdProp.Value 'root'
        if ($null -eq $zstdRootProp -or -not ($zstdRootProp.Value -is [string]) -or -not (Test-SafeRelative ([string]$zstdRootProp.Value))) {
            Fail 'component manifest has an invalid zstd.root'
        }
        else {
            $zstdRoot = [string]$zstdRootProp.Value
        }
        $zstdBase = @(Read-StringArray $zstdProp.Value 'sources' 'zstd.sources' $true)
    }
    if ($componentBase.Count -eq 0 -or $zigBase.Count -eq 0 -or ($null -ne $zstdRoot -and $zstdBase.Count -eq 0)) {
        Fail 'component manifest has an empty required source list'
    }

    $seenSource = New-OrdinalSet
    $seenZstd = New-OrdinalSet
    $seenInclude = New-OrdinalSet
    $seenFlag = New-OrdinalSet
    $seenZig = New-OrdinalSet
    foreach ($v in $componentBase) { Add-CheckedEntry $seenSource $v 'source'; $componentAll += $v }
    foreach ($v in $zstdBase) { Add-CheckedEntry $seenZstd $v 'zstd source'; $zstdAll += $v }
    foreach ($v in $includeBase) { Add-CheckedEntry $seenInclude $v 'include path'; $includeAll += $v }
    foreach ($v in $flagBase) { Add-CheckedEntry $seenFlag $v 'flag'; $flagAll += $v }
    foreach ($v in $zigBase) { Add-CheckedEntry $seenZig $v 'zig object'; $zigAll += $v }

    $platformsProp = Get-Prop $manifest 'platforms'
    $hasDefault = $false
    if ($null -eq $platformsProp -or $null -eq $platformsProp.Value) {
        Fail 'component manifest is missing platforms'
    }
    else {
        foreach ($platform in $platformsProp.Value.PSObject.Properties) {
            if ($platform.Name -eq 'default') { $hasDefault = $true }
            if ($null -eq $platform.Value -or -not ($platform.Value -is [System.Management.Automation.PSCustomObject])) {
                Fail ("component manifest platform '{0}' is not an object" -f $platform.Name)
                continue
            }
            $ps = @(Read-StringArray $platform.Value 'sources' ("platforms.{0}.sources" -f $platform.Name) $false)
            $pz = @(Read-StringArray $platform.Value 'zstd_sources' ("platforms.{0}.zstd_sources" -f $platform.Name) $false)
            $pi = @(Read-StringArray $platform.Value 'include_paths' ("platforms.{0}.include_paths" -f $platform.Name) $false)
            $pf = @(Read-StringArray $platform.Value 'flags' ("platforms.{0}.flags" -f $platform.Name) $false)
            foreach ($v in $ps) { Add-CheckedEntry $seenSource $v 'platform source'; $componentAll += $v }
            foreach ($v in $pz) { Add-CheckedEntry $seenZstd $v 'platform zstd source'; $zstdAll += $v }
            foreach ($v in $pi) { Add-CheckedEntry $seenInclude $v 'platform include path'; $includeAll += $v }
            foreach ($v in $pf) { Add-CheckedEntry $seenFlag $v 'platform flag'; $flagAll += $v }
        }
    }
    if (-not $hasDefault) { Fail 'component manifest has no platforms.default' }

    $inputExists = $true
    foreach ($rel in $componentAll) {
        if (-not (Test-SafeRelative $rel)) { Fail ("component manifest has unsafe source path: {0}" -f $rel); $inputExists = $false; continue }
        $full = Join-Path $componentRoot $rel
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
            Fail ("component manifest source is missing: {0}" -f $rel)
            $inputExists = $false
        }
    }
    foreach ($rel in $zigAll) {
        if (-not (Test-SafeRelative $rel)) { Fail ("component manifest has unsafe zig path: {0}" -f $rel); $inputExists = $false; continue }
        $full = Join-Path $componentRoot $rel
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
            Fail ("component manifest zig object is missing: {0}" -f $rel)
            $inputExists = $false
        }
    }
    foreach ($rel in $includeAll) {
        if (-not (Test-SafeRelative $rel)) { Fail ("component manifest has unsafe include path: {0}" -f $rel); $inputExists = $false; continue }
        $full = Join-Path $componentRoot $rel
        if (-not (Test-Path -LiteralPath $full -PathType Container)) {
            Fail ("component manifest include path is missing: {0}" -f $rel)
            $inputExists = $false
        }
    }
    if ($null -ne $zstdRoot) {
        foreach ($rel in $zstdAll) {
            if (-not (Test-SafeRelative $rel)) { Fail ("component manifest has unsafe zstd path: {0}" -f $rel); $inputExists = $false; continue }
            $full = Join-Path (Join-Path $componentRoot $zstdRoot) $rel
            if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
                Fail ("component manifest zstd source is missing: {0}/{1}" -f $zstdRoot, $rel)
                $inputExists = $false
            }
        }
        $zstdRootFull = Join-Path $componentRoot $zstdRoot
        if (-not (Test-Path -LiteralPath $zstdRootFull -PathType Container)) {
            Fail ("component manifest zstd root is missing: {0}" -f $zstdRoot)
            $inputExists = $false
        }
    }
    $diskSources = @(Get-ChildItem -LiteralPath (Join-Path $componentRoot 'src') -Filter '*.c' -File | ForEach-Object { 'src/' + $_.Name })
    foreach ($disk in $diskSources) {
        if ($componentAll -notcontains $disk) {
            Fail ("component manifest omits source file on disk: {0}" -f $disk)
            $inputExists = $false
        }
    }
    foreach ($rel in $componentAll) {
        if ($rel -notlike 'src/*.c') {
            Fail ("component source is outside src/*.c: {0}" -f $rel)
            $inputExists = $false
        }
    }
    if ($inputExists -and $failed -eq 0) {
        Pass ("component manifest ({0} sources, {1} zstd, {2} includes, {3} zig objects, {4} platform lists)" -f $componentBase.Count, $zstdBase.Count, $includeAll.Count, $zigAll.Count, @($platformsProp.Value.PSObject.Properties).Count)
    }
}

$consumerFiles = [ordered]@{
    'core' = Join-Path $repos 'holotheca-core\build.zig'
    'cli'  = Join-Path $repos 'holotheca-cli\build.zig'
}
$sourceBasenames = New-OrdinalSet
foreach ($rel in @($componentAll + $zigAll + $zstdAll)) {
    $base = [System.IO.Path]::GetFileName($rel)
    if (-not [string]::IsNullOrWhiteSpace($base)) { [void]$sourceBasenames.Add($base) }
}
foreach ($name in $consumerFiles.Keys) {
    $path = $consumerFiles[$name]
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        Fail ("{0} build.zig not found" -f $name)
        continue
    }
    $text = Get-Content -LiteralPath $path -Raw -Encoding UTF8
    $clean = [regex]::Replace($text, '(?s)/\*.*?\*/', '')
    $clean = [regex]::Replace($clean, '(?m)//.*$', '')
    if ($clean -notmatch 'build-manifest\.json') {
        Fail ("{0} build.zig does not read the component build-manifest.json" -f $name)
        continue
    }
    $hits = @()
    foreach ($base in @($sourceBasenames | Sort-Object)) {
        $pattern = '"([^"\r\n]*[\\/])?' + [regex]::Escape($base) + '"'
        if ($clean -match $pattern) {
            $hits += ("{0} ({1})" -f $base, $Matches[0])
        }
    }
    if ($hits.Count -gt 0) {
        Fail ("{0} privately enumerates component inputs: {1}" -f $name, ($hits -join '; '))
    }
    else {
        Pass ("{0} consumes the component manifest; no private component enumeration" -f $name)
    }
}

# --- 3. plugin manifests vs the spec header ABI --------------------------
$pluginRepos = @(
    'holotheca-driver-paged',
    'holotheca-driver-dir',
    'holotheca-driver-table',
    'holotheca-query-text',
    'holotheca-query-align'
)
if ($null -ne $actual -and $actual -ne '') {
    foreach ($repo in $pluginRepos) {
        $srcDir = Join-Path $repos "$repo\src"
        if (-not (Test-Path -LiteralPath $srcDir)) {
            Fail ("{0} has no src directory" -f $repo)
            continue
        }
        $files = @(Get-ChildItem -LiteralPath $srcDir -Filter *.zig)
        if ($files.Count -eq 0) {
            Fail ("{0} has no Zig source" -f $repo)
            continue
        }
        $found = 0
        $mismatch = $false
        foreach ($file in $files) {
            $text = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8
            foreach ($match in [regex]::Matches($text, '"abi"\s*:\s*(\d+)')) {
                $found++
                if ($match.Groups[1].Value -ne $actual) {
                    Fail ("{0}: manifest says abi {1}, spec header says {2}" -f $repo, $match.Groups[1].Value, $actual)
                    $mismatch = $true
                }
            }
        }
        if ($found -eq 0) {
            Fail ("{0}: no manifest abi found" -f $repo)
        }
        elseif (-not $mismatch) {
            Pass ("{0} manifest abi {1}" -f $repo, $actual)
        }
    }
}

# --- 4. no second copy of the contract -----------------------------------
$sdkConsumers = $pluginRepos + @('holotheca-cli')
foreach ($repo in $sdkConsumers) {
    $srcDir = Join-Path $repos "$repo\src"
    $buildFile = Join-Path $repos "$repo\build.zig"
    $importsSdk = $false
    $copies = New-Object System.Collections.Generic.List[string]
    if (Test-Path -LiteralPath $srcDir) {
        foreach ($file in Get-ChildItem -LiteralPath $srcDir -Filter *.zig) {
            $text = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8
            if ($text -match '@import\("holo_sdk"\)') { $importsSdk = $true }
            if ($text -match 'const\s+Holo(HostApi|Call|Result|Error)\s*=\s*extern struct') {
                $copies.Add(("{0}: local contract struct" -f $file.Name))
            }
            if ($text -match 'fn\s+opId\s*\(') {
                $copies.Add(("{0}: local opId" -f $file.Name))
            }
        }
    }
    $wiresSdk = $false
    if (Test-Path -LiteralPath $buildFile) {
        $buildText = Get-Content -LiteralPath $buildFile -Raw -Encoding UTF8
        if ($buildText -match 'addImport\("holo_sdk"') { $wiresSdk = $true }
    }
    if (-not $importsSdk) {
        Fail ("{0}: source does not import the SDK module" -f $repo)
    }
    elseif (-not $wiresSdk) {
        Fail ("{0}: build.zig does not wire holo_sdk" -f $repo)
    }
    elseif ($copies.Count -gt 0) {
        Fail ("{0} keeps a private copy of the contract: {1}" -f $repo, ($copies -join '; '))
    }
    else {
        Pass ("{0} uses the shared SDK contract" -f $repo)
    }
}

if ($failed -ne 0) {
    Write-Host ("check-contract: {0} problem(s)" -f $failed)
    exit 1
}
Write-Host 'check-contract: ok'
exit 0
