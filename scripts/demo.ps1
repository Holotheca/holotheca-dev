# SPDX-License-Identifier: Apache-2.0
$ErrorActionPreference = 'Continue'
$dev = Split-Path -Parent $PSScriptRoot
$root = Split-Path -Parent (Split-Path -Parent $dev)
$build = Join-Path $root '.work\build'
$unit = Join-Path $dev 'fixtures\unit-demo'

& (Join-Path $PSScriptRoot 'build.ps1')
if ($LASTEXITCODE -ne 0 -or -not (Test-Path (Join-Path $build 'holotheca.exe'))) {
    throw 'build failed'
}

& (Join-Path $build 'holotheca.exe') demo $unit `
    (Join-Path $build 'paged.dll') (Join-Path $build 'text.dll') 2>&1
exit $LASTEXITCODE
