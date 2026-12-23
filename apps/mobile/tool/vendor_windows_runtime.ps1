[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$destination = Join-Path $root 'assets\windows_runtime'
# Xray v26.11.9 plus the decoy hello (sockopt dialMode "Decoy222"), built from
# Parsabrg/Xray-core: the v26.11.9 release zip with only xray.exe rebuilt.
$xrayVersion = 'v26.11.9-nebula.3'
$xrayHash = 'B8F1BE6E0B9807D93124846B9D011C40251452C0B1C4F670768D636670CEF740'
$hysteriaHash = 'E7548E893A8AF8E50126595795641201433BA820907BA63E8FD931899B39B84A'
# The DNS tunnel's engine (docs/runbooks/dns-tunnel.md): the same release Android ships.
$cottenVersion = 'v2026.11.04.181141-ac8e86e'
$cottenHash = 'AEEE85C249D9DCAEAFD976B6640ED90BD539C19143858026DD7C359441323C48'
# The DNS tunnel's other engines, the releases Android ships: StormDNS (MIT)
# and Nebula's Soar bridge (Apache-2.0, services/soar-bridge).
$stormVersion = 'v2026.05.13.223445-87348df'
$stormHash = '090049525FE044D2EBDF0BC620F5F0E85EFA26C562BCF61654BDF486D3293A48'
$soarVersion = 'soar-bridge-v0.2.8'
$soarHash = 'D77F382D2B0610A8A3E5E4529CEE954B6DA5A0493F07E7220AEB48965A36ED91'
# Cloudflare WARP (patterniha/Aether, AGPL-3.0, built from Parsabrg/Aether with --socks-auth): the release Android ships.
# aether.exe and its Psiphon ("Leave outside Iran"), found beside it;
# the archive also carries Tor's, unused.
$aetherVersion = 'v2.5.4-nebula.1'
$aetherHash = 'FCC91BA95DD5BEC2006B61965EC449769164B1EFF24615ECC553581F848C1F61'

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
$stormZip = Join-Path $env:TEMP 'nebula-stormdns-windows.zip'
try {
    Get-VerifiedAsset "https://github.com/Parsabrg/Xray-core/releases/download/$xrayVersion/Xray-windows-64.zip" $temporary $xrayHash
    Expand-Archive -LiteralPath $temporary -DestinationPath $destination -Force
    if (-not (Test-Path -LiteralPath (Join-Path $destination 'wintun.dll'))) {
        throw 'The Xray Windows archive did not contain wintun.dll.'
    }
    # Its routing data, cut to what the app names (26 MB of every country).
    python (Join-Path $root 'tool\trim_geodata.py') $destination
    if ($LASTEXITCODE -ne 0) { throw 'Trimming the Xray routing data failed.' }
    Get-VerifiedAsset 'https://github.com/HyNetworks/hysteria/releases/download/app/v2.14.1/hysteria-windows-amd64.exe' (Join-Path $destination 'hysteria.exe') $hysteriaHash
    Get-VerifiedAsset "https://github.com/WhiteDNS/CottenDNS/releases/download/$cottenVersion/CottenDns_Client_Windows_AMD64.zip" $cottenZip $cottenHash
    $cottenFolder = Join-Path $env:TEMP 'nebula-cottendns-windows'
    Expand-Archive -LiteralPath $cottenZip -DestinationPath $cottenFolder -Force
    Copy-Item -LiteralPath (Join-Path $cottenFolder "CottenDns_Client_Windows_AMD64_$cottenVersion.exe") -Destination (Join-Path $destination 'cottendns_client.exe') -Force
    Remove-Item -LiteralPath $cottenFolder -Recurse -Force
    Get-VerifiedAsset "https://github.com/NullRoute1970/StormDNS/releases/download/$stormVersion/StormDNS_Client_Windows_AMD64.zip" $stormZip $stormHash
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $stormArchive = [IO.Compression.ZipFile]::OpenRead($stormZip)
    try {
        $entry = $stormArchive.GetEntry("StormDNS_Client_Windows_AMD64_$stormVersion.exe")
        if ($null -eq $entry) { throw 'The StormDNS Windows archive did not contain its client.' }
        [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, (Join-Path $destination 'stormdns_client.exe'), $true)
    }
    finally {
        $stormArchive.Dispose()
    }
    Get-VerifiedAsset "https://github.com/Parsabrg/nebula-vpn/releases/download/$soarVersion/nebula-soar-windows-amd64.exe" (Join-Path $destination 'nebula_soar.exe') $soarHash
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
    if (Test-Path -LiteralPath $stormZip) { Remove-Item -LiteralPath $stormZip -Force }
}
