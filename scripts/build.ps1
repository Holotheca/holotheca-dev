# SPDX-License-Identifier: Apache-2.0
# Build the first Holotheca vertical slice with Zig 0.17.1 + C.
$ErrorActionPreference = 'Continue'

$repos = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$root = Split-Path -Parent $repos
$build = Join-Path $root '.work\build'
New-Item -ItemType Directory -Force -Path $build | Out-Null

$spec = Join-Path $repos 'holotheca-spec\include'
$platformInc = Join-Path $repos 'holotheca-platform\include'
$coreInc = Join-Path $repos 'holotheca-core\include'

Write-Host '== platform =='
& zig cc -fno-sanitize=all -c (Join-Path $repos 'holotheca-platform\src\platform.c') `
    -I $platformInc -o (Join-Path $build 'platform.o')
if ($LASTEXITCODE -ne 0) { throw 'platform compile failed' }
& zig ar rcs (Join-Path $build 'libplatform.a') (Join-Path $build 'platform.o')
if ($LASTEXITCODE -ne 0) { throw 'platform archive failed' }

Write-Host '== core =='
& zig cc -fno-sanitize=all -c (Join-Path $repos 'holotheca-core\src\core.c') `
    -I $spec -I $platformInc -I $coreInc -o (Join-Path $build 'core.o')
if ($LASTEXITCODE -ne 0) { throw 'core compile failed' }
& zig ar rcs (Join-Path $build 'libcore.a') (Join-Path $build 'core.o')
if ($LASTEXITCODE -ne 0) { throw 'core archive failed' }

Write-Host '== plugins =='
Push-Location $build
try {
    & zig build-lib (Join-Path $repos 'holotheca-driver-paged\src\paged.zig') `
        --name paged -dynamic -O ReleaseSmall
    if ($LASTEXITCODE -ne 0) { throw 'paged plugin build failed' }

    & zig build-lib (Join-Path $repos 'holotheca-query-text\src\text.zig') `
        --name text -dynamic -O ReleaseSmall
    if ($LASTEXITCODE -ne 0) { throw 'text plugin build failed' }

    Write-Host '== cli =='
    & zig build-exe (Join-Path $repos 'holotheca-cli\src\main.zig') `
        --name holotheca -O ReleaseSmall -L $build -lcore -lplatform -lc
    if ($LASTEXITCODE -ne 0) { throw 'cli build failed' }
} finally {
    Pop-Location
}

Write-Host "built: $build"
Get-ChildItem $build | Select-Object Name, Length
