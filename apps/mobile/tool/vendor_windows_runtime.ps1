[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$destination = Join-Path $root 'assets\windows_runtime'
$xrayVersion = 'v26.11.9'
$xrayHash = '1262522266337B824F07BEB8E1375786B437683B3890105469088F8E17E0A69D'
$hysteriaHash = '6EE18E99F826670A249AD20400C536900CB6FB5369237E30768DF9032AC92D80'
# The DNS tunnel's engine (docs/runbooks/dns-tunnel.md): the same release Android ships.
$cottenVersion = 'v2026.11.03.161534-be99443'
$cottenHash = 'B62C43CA8E75890598F4FAEB4EBCFD3BB0D0709A98B25CD1F3E3A8440B342B43'
# Cloudflare WARP (patterniha/Aether, AGPL-3.0, built from Parsabrg/Aether with --socks-auth): the release Android ships.
# aether.exe and its Psiphon ("Leave outside Iran"), found beside it;
# the archive also carries Tor's, unused.
$aetherVersion = 'v2.5.2-nebula.3'
$aetherHash = '25FC5A2BC794D8F9C97F8CB9C8CF6F90BA2FE4D2AA602E608C9D58FC529D680F'

New-Item -ItemType Directory -Path $destination -Force | Out-Null

function Get-VerifiedAsset([string]$Url, [string]$Destination, [string]$ExpectedHash) {
    Invoke-WebRequest -Uri $Url -OutFile $Destination
    $actual = (Get-FileHash -LiteralPath $Destination -Algorithm SHA256).Hash
    if ($actual -ne $ExpectedHash) {
        throw "SHA-256 mismatch for $(Split-Path $Destination -Leaf): expected $ExpectedHash, got $actual"
    }
}

$temporary = Join-Path $env:TEMP 'nebula-xray-windows.zip'
$cottenZip = Join-Path $env:TEMP 'nebula-cottendns-windows.zip'
$aetherZip = Join-Path $env:TEMP 'nebula-aether-windows.zip'
try {
    Get-VerifiedAsset "https://github.com/XTLS/Xray-core/releases/download/$xrayVersion/Xray-windows-64.zip" $temporary $xrayHash
    Expand-Archive -LiteralPath $temporary -DestinationPath $destination -Force
    if (-not (Test-Path -LiteralPath (Join-Path $destination 'wintun.dll'))) {
        throw 'The official Xray Windows archive did not contain wintun.dll.'
    }
    # Its routing data, cut to what the app names (26 MB of every country).
    python (Join-Path $root 'tool\trim_geodata.py') $destination
    if ($LASTEXITCODE -ne 0) { throw 'Trimming the Xray routing data failed.' }
    Get-VerifiedAsset 'https://github.com/HyNetworks/hysteria/releases/download/app/v2.14.0/hysteria-windows-amd64.exe' (Join-Path $destination 'hysteria.exe') $hysteriaHash
    Get-VerifiedAsset "https://github.com/WhiteDNS/CottenDNS/releases/download/$cottenVersion/CottenDns_Client_Windows_AMD64.zip" $cottenZip $cottenHash
    $cottenFolder = Join-Path $env:TEMP 'nebula-cottendns-windows'
    Expand-Archive -LiteralPath $cottenZip -DestinationPath $cottenFolder -Force
    Copy-Item -LiteralPath (Join-Path $cottenFolder "CottenDns_Client_Windows_AMD64_$cottenVersion.exe") -Destination (Join-Path $destination 'cottendns_client.exe') -Force
    Remove-Item -LiteralPath $cottenFolder -Recurse -Force
    Get-VerifiedAsset "https://github.com/Parsabrg/Aether/releases/download/$aetherVersion/aether-windows-x86_64.zip" $aetherZip $aetherHash
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [IO.Compression.ZipFile]::OpenRead($aetherZip)
    try {
        foreach ($pair in @(@('aether.exe', 'aether.exe'), @('pt/psiphon-tunnel-core.exe', 'psiphon-tunnel-core.exe'))) {
            $entry = $archive.GetEntry($pair[0])
            if ($null -eq $entry) { throw "The Aether Windows archive did not contain $($pair[0])." }
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, (Join-Path $destination $pair[1]), $true)
        }
    }
    finally {
        $archive.Dispose()
    }
}
finally {
    if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -Force }
    if (Test-Path -LiteralPath $cottenZip) { Remove-Item -LiteralPath $cottenZip -Force }
    if (Test-Path -LiteralPath $aetherZip) { Remove-Item -LiteralPath $aetherZip -Force }
}
