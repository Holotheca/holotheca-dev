# SPDX-License-Identifier: Apache-2.0
# Data mutation fuzzing with CRC repair: flip bytes inside manifest.json or the
# payload, then patch the stored CRC so extraction succeeds. This pushes the
# mutation past the CRC gate into JSON parsing / manifest validation.
#
# Usage: scripts/fuzz-unpack-data.ps1 [-Iterations 300] [-Mutations 3]
param(
    [int]$Iterations = 300,
    [int]$Mutations = 3,
    [string]$Entry = ''
)

$ErrorActionPreference = 'Continue'

$dev = Split-Path -Parent $PSScriptRoot
$root = Split-Path -Parent (Split-Path -Parent $dev)
$build = Join-Path $root '.work\build'
$cli = Join-Path $build 'holotheca.exe'
$unit = Join-Path $dev 'fixtures\unit-demo'

if (-not (Test-Path $cli)) {
    throw 'build first (scripts/build.ps1)'
}

function Get-U16([byte[]]$bytes, [int]$offset) {
    return [int]$bytes[$offset] + ([int]$bytes[$offset + 1] -shl 8)
}

function Get-U32([byte[]]$bytes, [int]$offset) {
    return [uint32]([uint32]$bytes[$offset] -bor ([uint32]$bytes[$offset + 1] -shl 8) -bor
        ([uint32]$bytes[$offset + 2] -shl 16) -bor ([uint32]$bytes[$offset + 3] -shl 24))
}

function Set-U32([byte[]]$bytes, [int]$offset, [uint32]$value) {
    $bytes[$offset] = [byte]($value -band 0xFF)
    $bytes[$offset + 1] = [byte](($value -shr 8) -band 0xFF)
    $bytes[$offset + 2] = [byte](($value -shr 16) -band 0xFF)
    $bytes[$offset + 3] = [byte](($value -shr 24) -band 0xFF)
}

$script:crcTable = New-Object 'uint32[]' 256
for ($i = 0; $i -lt 256; $i++) {
    [uint32]$c = [uint32]$i
    for ($k = 0; $k -lt 8; $k++) {
        if (($c -band 1) -ne 0) { $c = [uint32]([uint32]3988292384 -bxor ($c -shr 1)) }
        else { $c = [uint32]($c -shr 1) }
    }
    $script:crcTable[$i] = $c
}

function Get-Crc32([byte[]]$bytes, [int]$offset, [int]$length) {
    [uint32]$crc = [uint32]::MaxValue
    for ($i = 0; $i -lt $length; $i++) {
        $index = [int](($crc -bxor [uint32]$bytes[$offset + $i]) -band 0xFF)
        $crc = [uint32]($script:crcTable[$index] -bxor ($crc -shr 8))
    }
    return [uint32]($crc -bxor [uint32]::MaxValue)
}

# Returns entries with the offsets needed to mutate data and patch both CRCs.
function Get-ZipEntries([byte[]]$bytes) {
    $eocd = -1
    $lowest = [Math]::Max(0, $bytes.Length - 65557)
    for ($i = $bytes.Length - 22; $i -ge $lowest; $i--) {
        if ((Get-U32 $bytes $i) -eq 0x06054B50) { $eocd = $i; break }
    }
    if ($eocd -lt 0) { throw 'no end record' }
    $count = Get-U16 $bytes ($eocd + 10)
    $position = [int](Get-U32 $bytes ($eocd + 16))
    $entries = @()
    for ($i = 0; $i -lt $count; $i++) {
        if ((Get-U32 $bytes $position) -ne 0x02014B50) { throw 'bad central entry' }
        $nameLen = Get-U16 $bytes ($position + 28)
        $extraLen = Get-U16 $bytes ($position + 30)
        $commentLen = Get-U16 $bytes ($position + 32)
        $localOffset = [int](Get-U32 $bytes ($position + 42))
        $size = (Get-U32 $bytes ($position + 24))
        $name = [Text.Encoding]::UTF8.GetString($bytes, $position + 46, $nameLen)
        $localNameLen = Get-U16 $bytes ($localOffset + 26)
        $localExtraLen = Get-U16 $bytes ($localOffset + 28)
        $dataOffset = $localOffset + 30 + $localNameLen + $localExtraLen
        $entries += [pscustomobject]@{
            name         = $name
            central      = $position
            local        = $localOffset
            dataOffset   = $dataOffset
            size         = [int]$size
        }
        $position += 46 + $nameLen + $extraLen + $commentLen
    }
    return $entries
}

$work = Join-Path $env:TEMP ('holotheca-fuzz-data-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work | Out-Null
try {
    $base = Join-Path $work 'base.holo'
    & $cli pack $unit $base | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'could not pack the base archive' }
    $baseBytes = [IO.File]::ReadAllBytes($base)
    $entries = Get-ZipEntries $baseBytes
    $targets = $entries | Where-Object { $_.name -ne '''' }
    if ($Entry -ne '') {
        $targets = $targets | Where-Object { $_.name -eq $Entry }
        if ($targets.Count -eq 0) { throw ('entry not found: ' + $Entry) }
    }

    $random = New-Object System.Random(777)
    $crashes = 0
    $accepted = 0
    $rejected = 0
    for ($i = 0; $i -lt $Iterations; $i++) {
        $bytes = [byte[]]$baseBytes.Clone()
        $target = $targets[$random.Next(0, $targets.Count)]
        for ($m = 0; $m -lt $Mutations; $m++) {
            $offset = $target.dataOffset + $random.Next(0, [Math]::Max(1, $target.size))
            $bytes[$offset] = [byte]$random.Next(0, 256)
        }
        $crc = Get-Crc32 $bytes $target.dataOffset $target.size
        Set-U32 $bytes ($target.local + 14) $crc
        Set-U32 $bytes ($target.central + 16) $crc
        $case = Join-Path $work 'case.holo'
        $out = Join-Path $work ('out-' + $i)
        [IO.File]::WriteAllBytes($case, $bytes)
        & $cli unpack $case $out 2>$null | Out-Null
        $code = $LASTEXITCODE
        if ($code -lt 0) {
            $crashes++
            Write-Host ("  CRASH  iteration {0} ({1}) exit {2} (0x{3:X8})" -f `
                $i, $target.name, $code, [uint32]$code)
        }
        elseif ($code -eq 0) { $accepted++ } else { $rejected++ }
        if (Test-Path $out) { Remove-Item $out -Recurse -Force -ErrorAction SilentlyContinue }
    }

    Write-Host ("fuzz-unpack-data: {0} iterations over {1} entries -> {2} accepted, {3} rejected, {4} crash(es)" -f `
        $Iterations, $targets.Count, $accepted, $rejected, $crashes)
    if ($crashes -ne 0) {
        Write-Host 'fuzz-unpack-data: FAILED'
        exit 1
    }
    Write-Host 'fuzz-unpack-data: ok'
    exit 0
}
finally {
    Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
}
