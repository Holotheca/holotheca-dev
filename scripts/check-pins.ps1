# SPDX-License-Identifier: Apache-2.0
# Verify that every checkout under repos/ matches the pin in repos.yaml.
# Exit code 1 on drift. Does not modify anything.
$ErrorActionPreference = 'Continue'

$dev = Split-Path -Parent $PSScriptRoot          # ...\repos\holotheca-dev
$repos = Split-Path -Parent $dev                 # ...\repos
$yaml = Join-Path $dev 'repos.yaml'

if (-not (Test-Path $yaml)) { Write-Host "missing $yaml"; exit 2 }
if (-not (Test-Path $repos)) { Write-Host "missing $repos"; exit 2 }

# Minimal line-oriented parse: "  <repo>:" then "    commit: <sha>" / "    tag: <name>".
$pins = @{}
$current = $null
foreach ($line in Get-Content $yaml) {
    if ($line -match '^  ([A-Za-z0-9._-]+):\s*$') {
        $current = $Matches[1]
        continue
    }
    if ($null -ne $current -and $line -match '^\s{4}(commit|tag):\s*(\S+)\s*$') {
        $pins[$current] = @{ kind = $Matches[1]; value = $Matches[2] }
        $current = $null
    }
}

if ($pins.Count -eq 0) { Write-Host 'repos.yaml contains no pins'; exit 2 }

$failed = 0
Write-Host ("pin file: {0} ({1} pinned)" -f $yaml, $pins.Count)

foreach ($name in ($pins.Keys | Sort-Object)) {
    $dir = Join-Path $repos $name
    if (-not (Test-Path (Join-Path $dir '.git'))) {
        Write-Host "MISSING  $name (not checked out)"
        $failed++
        continue
    }
    $head = (git -C $dir rev-parse HEAD 2>&1 | Select-Object -First 1)
    $dirty = (git -C $dir status --porcelain 2>&1 | Measure-Object).Count

    $pin = $pins[$name]
    if ($pin.kind -eq 'commit') {
        $ok = $head -eq $pin.value
        $shown = $head.Substring(0, [Math]::Min(12, $head.Length))
        if ($ok) { Write-Host ("OK       {0,-24} {1}" -f $name, $shown) }
        else {
            Write-Host ("DRIFT    {0,-24} head={1} pinned={2}" -f $name, $shown, $pin.value.Substring(0, 12))
            $failed++
        }
    }
    else {
        $tagCommit = (git -C $dir rev-list -n 1 $pin.value 2>&1 | Select-Object -First 1)
        if ($tagCommit -eq $head) { Write-Host ("OK       {0,-24} tag={1}" -f $name, $pin.value) }
        else {
            Write-Host ("DRIFT    {0,-24} tag={1} does not point at HEAD" -f $name, $pin.value)
            $failed++
        }
    }
    if ($dirty -gt 0) { Write-Host ("DIRTY    {0,-24} {1} uncommitted change(s)" -f $name, $dirty) }
}

if ($failed -ne 0) { Write-Host "check-pins: $failed drift(s)"; exit 1 }
Write-Host 'check-pins: ok'
exit 0
