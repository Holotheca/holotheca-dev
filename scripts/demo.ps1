# SPDX-License-Identifier: Apache-2.0
# Build, pin the plugins in .work/build/plugins.lock, then run the demo through
# the lock file (no bare DLL paths).
$ErrorActionPreference = 'Continue'
$dev = Split-Path -Parent $PSScriptRoot
$root = Split-Path -Parent (Split-Path -Parent $dev)
$build = Join-Path $root '.work\build'
$unit = Join-Path $dev 'fixtures\unit-demo'

& (Join-Path $PSScriptRoot 'build.ps1')
if ($LASTEXITCODE -ne 0 -or -not (Test-Path (Join-Path $build 'holotheca.exe'))) {
    throw 'build failed'
}

& (Join-Path $PSScriptRoot 'write-lock.ps1')
if ($LASTEXITCODE -ne 0) {
    throw 'write-lock failed'
}

& (Join-Path $build 'holotheca.exe') demo $unit (Join-Path $build 'plugins.lock') 2>&1
exit $LASTEXITCODE
