# SPDX-License-Identifier: Apache-2.0
# Measure test counts instead of trusting prose. Prints one line per repo and
# a total, so status docs can point here rather than copying numbers.
$ErrorActionPreference = 'Stop'

$dev = Split-Path -Parent $PSScriptRoot
$root = Split-Path -Parent (Split-Path -Parent $dev)

function Get-PassCount {
    param([string]$Directory, [string]$Script = '')
    Push-Location $Directory
    try {
        if ($Script -ne '') {
            $output = & (Join-Path $Directory $Script) 6>&1
        }
        else {
            $output = & zig build test 2>&1
        }
    }
    finally {
        Pop-Location
    }
    return ($output | Where-Object { $_ -match '^PASS ' } | Measure-Object).Count
}

$results = [ordered]@{}
$results['platform'] = Get-PassCount (Join-Path $root 'repos\holotheca-platform')
$results['components'] = Get-PassCount (Join-Path $root 'repos\holotheca-components-base')
$results['core'] = Get-PassCount (Join-Path $root 'repos\holotheca-core')
$results['conformance'] = Get-PassCount (Join-Path $root 'repos\holotheca-conformance') 'run.ps1'
$results['spec'] = 1   # static assertions, reported as one line
$results['sdk'] = 1    # smoke check, reported as one line

$total = 0
foreach ($key in $results.Keys) {
    Write-Host ("{0,-11} {1}" -f $key, $results[$key])
    $total += $results[$key]
}
Write-Host ("{0,-11} {1}" -f 'total', $total)
