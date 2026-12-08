# Stage a USB-only native test bundle. This script performs no installation.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Destination,
    [Parameter(Mandatory)][string]$LibusbCopyright
)
$ErrorActionPreference = 'Stop'
$radioRoot = Split-Path $PSScriptRoot -Parent
$repo = Split-Path $radioRoot -Parent
$Destination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Destination)
if (Test-Path -LiteralPath $Destination) { throw "Destination already exists: $Destination" }

$files = [ordered]@{
    'mt76x2uradio\scripts\Test-AirDropRx.ps1' = 'mt76x2uradio\scripts\Test-AirDropRx.ps1'
    'mt76x2uradio\scripts\Restore-UsbWifi.ps1' = 'mt76x2uradio\scripts\Restore-UsbWifi.ps1'
    'mt76x2uradio\build\scripts\airdrop-beacon.ps1' = 'mt76x2uradio\build\scripts\airdrop-beacon.ps1'
    'mt76x2uradio\build\radio_mt76x2u\Release\nekodrop-radio-mt76x2u.exe' = 'mt76x2uradio\build\radio_mt76x2u\Release\nekodrop-radio-mt76x2u.exe'
    'mt76x2uradio\build\radio_mt76x2u\Release\libusb-1.0.dll' = 'mt76x2uradio\build\radio_mt76x2u\Release\libusb-1.0.dll'
    'mt76x2uradio\firmware\mt7662.bin' = 'mt76x2uradio\firmware\mt7662.bin'
    'mt76x2uradio\firmware\mt7662_rom_patch.bin' = 'mt76x2uradio\firmware\mt7662_rom_patch.bin'
    'mt76x2uradio\firmware\LICENCE.ralink' = 'mt76x2uradio\firmware\LICENCE.ralink'
    'third_party\winawdl\build\awdl\awdld.exe' = 'third_party\winawdl\build\awdl\awdld.exe'
    'third_party\winawdl\build\awdl\wintun.dll' = 'third_party\winawdl\build\awdl\wintun.dll'
    'third_party\winawdl\deps\wintun\LICENSE.txt' = 'licenses\Wintun.txt'
    'third_party\winawdl\awdl\LICENSE' = 'licenses\WinAWDL.txt'
    'mt76x2uradio\third_party\devourer-mt76x2u\LICENSE' = 'licenses\devourer.txt'
    'LICENSE' = 'licenses\nekodrop.txt'
    'docs\MT7612U-USB.md' = 'docs\MT7612U-USB.md'
}
$engineDir = 'mt76x2uradio\build\native-airdrop'
foreach ($name in 'LICENSE','cpio.py','engine.py','identity.py','mdns.py','nekodrop_identity.py',
                   'netif.py','receiver.py','redact.py','sender.py','transfer.py') {
    $relative = Join-Path $engineDir $name
    $files[$relative] = $relative
}
foreach ($relative in $files.Keys) {
    $source = Join-Path $repo $relative
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "Missing staged file: $source" }
}
$copyright = Get-Item -LiteralPath $LibusbCopyright
if ($copyright.PSIsContainer) { throw 'Pass the libusb copyright file used by the build.' }

foreach ($relative in $files.Keys) {
    $target = Join-Path $Destination $files[$relative]
    New-Item -ItemType Directory -Force (Split-Path $target -Parent) | Out-Null
    Copy-Item -LiteralPath (Join-Path $repo $relative) -Destination $target
}
Copy-Item -LiteralPath $copyright.FullName -Destination (Join-Path $Destination 'licenses\libusb.txt')
Write-Host "USB test bundle staged at $Destination"
