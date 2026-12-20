# SPDX-License-Identifier: Apache-2.0
# Build the vertical slice by asking each repo to build itself, then assemble
# the artifacts into .work/build. This is ADR-0002 clause 7 in action: no repo
# is compiled "from the outside"; the dev script only sequences and copies.
$ErrorActionPreference = 'Stop'

$dev = Split-Path -Parent $PSScriptRoot        # ...\repos\holotheca-dev
$repos = Split-Path -Parent $dev               # ...\repos
$root = Split-Path -Parent $repos              # workspace
$build = Join-Path $root '.work\build'
New-Item -ItemType Directory -Force -Path $build | Out-Null

function Invoke-RepoBuild([string]$name) {
    $dir = Join-Path $repos $name
    Write-Host ("== {0} ==" -f $name)
    Push-Location $dir
    try {
        & zig build
        if ($LASTEXITCODE -ne 0) { throw "$name build failed" }
    }
    finally {
        Pop-Location
    }
}

Invoke-RepoBuild 'holotheca-spec'
Invoke-RepoBuild 'holotheca-platform'
Invoke-RepoBuild 'holotheca-core'
Invoke-RepoBuild 'holotheca-driver-paged'
Invoke-RepoBuild 'holotheca-driver-dir'
Invoke-RepoBuild 'holotheca-driver-table'
Invoke-RepoBuild 'holotheca-query-align'
Invoke-RepoBuild 'holotheca-query-text'
Invoke-RepoBuild 'holotheca-cli'

Copy-Item (Join-Path $repos 'holotheca-cli\zig-out\bin\holotheca.exe') $build -Force
Copy-Item (Join-Path $repos 'holotheca-driver-paged\zig-out\bin\paged.dll') $build -Force
New-Item -ItemType Directory -Force -Path (Join-Path $build 'extra') | Out-Null
Copy-Item (Join-Path $repos 'holotheca-driver-dir\zig-out\bin\dir.dll') (Join-Path $build 'extra') -Force
Copy-Item (Join-Path $repos 'holotheca-driver-table\zig-out\bin\table.dll') (Join-Path $build 'extra') -Force
Copy-Item (Join-Path $repos 'holotheca-query-align\zig-out\bin\align.dll') (Join-Path $build 'extra') -Force
Copy-Item (Join-Path $repos 'holotheca-query-text\zig-out\bin\text.dll') $build -Force

Write-Host "assembled: $build"
Get-ChildItem $build | Select-Object Name, Length
