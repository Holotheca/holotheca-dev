# SPDX-License-Identifier: Apache-2.0
# Sign or verify the release artifacts in a build directory (ADR-0012).
#
# The signing key is never stored in the repository: it comes from
# -KeyHex or the HOLOTHECA_SIGNING_KEY environment variable. Missing key is a
# hard failure in sign mode, never a silent skip.
#
# Usage:
#   scripts/sign-release.ps1                     # sign .work/build
#   scripts/sign-release.ps1 -Build <dir> -Artifacts <dir>
#   scripts/sign-release.ps1 -Verify <public-key-hex>
param(
    [string]$Build = '',
    [string]$Artifacts = '',
    [string]$Verify = '',
    [string]$KeyHex = ''
)

$ErrorActionPreference = 'Stop'

$dev = Split-Path -Parent $PSScriptRoot
$root = Split-Path -Parent (Split-Path -Parent $dev)
if ($Build -eq '') {
    $Build = Join-Path $root '.work\build'
}
$cli = Join-Path $Build 'holotheca.exe'
if (-not (Test-Path $cli)) {
    throw "build first: $cli not found"
}

function Invoke-Cli([string[]]$arguments) {
    & $cli @arguments 2>&1 | Out-Null
    return $LASTEXITCODE
}

$targets = @()
$targets += Get-ChildItem -Path $Build -Filter '*.dll' -File | ForEach-Object { $_.FullName }
$lock = Join-Path $Build 'plugins.lock'
if (Test-Path $lock) {
    $targets += $lock
}
if ($Artifacts -ne '' -and (Test-Path $Artifacts)) {
    $targets += Get-ChildItem -Path $Artifacts -Filter '*.holo' -File | ForEach-Object { $_.FullName }
}
if ($targets.Count -eq 0) {
    throw "nothing to sign or verify under $Build"
}

if ($Verify -ne '') {
    $failed = 0
    foreach ($target in $targets) {
        $code = Invoke-Cli @('verify-sig', $Verify, $target)
        if ($code -ne 0) {
            Write-Host ("UNSIGNED or BAD  {0}" -f $target)
            $failed++
        }
        else {
            Write-Host ("ok                {0}" -f $target)
        }
    }
    Write-Host ("sign-release: {0} artifact(s), {1} failure(s)" -f $targets.Count, $failed)
    if ($failed -ne 0) {
        Write-Host 'sign-release: NOT VERIFIED'
        exit 1
    }
    Write-Host 'sign-release: verified'
    exit 0
}

if ($KeyHex -eq '') {
    $KeyHex = $env:HOLOTHECA_SIGNING_KEY
}
if ($KeyHex -eq '' -or $null -eq $KeyHex) {
    Write-Host 'sign-release: no signing key (use -KeyHex or HOLOTHECA_SIGNING_KEY)'
    Write-Host 'sign-release: refusing to report success without signing'
    exit 1
}
if ($KeyHex.Length -ne 64) {
    Write-Host 'sign-release: signing key must be 64 hex chars'
    exit 1
}

$publicKey = (& $cli pubkey $KeyHex 2>&1 | Out-String).Trim()
Write-Host ("sign-release: public key {0}" -f $publicKey)
Write-Host ("sign-release: publish this key in holotheca-spec; the private key never leaves your vault")

$failed = 0
foreach ($target in $targets) {
    $code = Invoke-Cli @('sign', $KeyHex, $target)
    if ($code -ne 0) {
        Write-Host ("could not sign     {0}" -f $target)
        $failed++
    }
    else {
        Write-Host ("signed             {0}" -f $target)
    }
}
Write-Host ("sign-release: {0} artifact(s), {1} failure(s)" -f $targets.Count, $failed)
if ($failed -ne 0) {
    exit 1
}
exit 0
