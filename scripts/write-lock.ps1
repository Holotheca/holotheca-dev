# SPDX-License-Identifier: Apache-2.0
# Generate plugins.lock for the assembled build directory.
# Each DLL is inspected for its manifest id, hashed, and pinned by relative path.
$ErrorActionPreference = 'Stop'

$dev = Split-Path -Parent $PSScriptRoot
$repos = Split-Path -Parent $dev
$root = Split-Path -Parent $repos
$build = Join-Path $root '.work\build'
$cli = Join-Path $build 'holotheca.exe'

if (-not (Test-Path $cli)) {
    throw 'build first (scripts/build.ps1)'
}

# A signing key in the environment makes the lock signed (ADR-0012); the
# loader requires signatures exactly when a public key is configured.
$signingKey = $env:HOLOTHECA_SIGNING_KEY
$entries = New-Object System.Collections.Generic.List[object]
foreach ($dll in (Get-ChildItem $build -Filter *.dll | Sort-Object Name)) {
    $output = (& $cli inspect $dll.FullName 2>$null | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($output)) {
        throw ("cannot inspect {0}" -f $dll.Name)
    }
    $manifest = $output | ConvertFrom-Json
    if (-not $manifest.id) {
        throw ("manifest of {0} has no id" -f $dll.Name)
    }
    $hash = (Get-FileHash $dll.FullName -Algorithm SHA256).Hash.ToLower()
    $entry = [ordered]@{ id = $manifest.id; path = $dll.Name; sha256 = $hash }
    if ($signingKey) {
        $sig = (& $cli sign-hex $signingKey $dll.FullName 2>$null | Out-String).Trim()
        if ($LASTEXITCODE -ne 0 -or $sig.Length -ne 128) {
            throw ("cannot sign {0}" -f $dll.Name)
        }
        $entry.sig = $sig
    }
    $entries.Add($entry)
}

$lock = [ordered]@{ version = 1; plugins = $entries }
$lockPath = Join-Path $build 'plugins.lock'
($lock | ConvertTo-Json -Depth 5) | Set-Content -Path $lockPath -Encoding ASCII

Write-Host ("wrote {0} ({1} plugin(s))" -f $lockPath, $entries.Count)
if (-not $signingKey) {
    # A regenerated lock invalidates any previous signature. A stale .sig is
    # worse than none: it would verify a file that is no longer this lock.
    $staleSig = $lockPath + '.sig'
    if (Test-Path $staleSig) {
        Remove-Item $staleSig -Force
        Write-Host 'removed stale plugins.lock.sig (lock regenerated unsigned)'
    }
}
if ($signingKey) {
    & $cli sign $signingKey $lockPath 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw 'lock signing failed'
    }
    $publicKey = (& $cli pubkey $signingKey 2>$null | Out-String).Trim()
    Write-Host ("signed lock with public key {0}" -f $publicKey)
}
