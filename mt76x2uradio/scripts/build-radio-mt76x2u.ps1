# Builds nekodrop-radio-mt76x2u.exe (the MT7612U USB radio daemon) and runs its
# offline unit tests. Compile only: never installs a driver, opens hardware or
# starts a radio.
#
# Toolchain: the VS 2022 Build Tools CMake, and a vcpkg with libusb-1.0 +
# pkgconf for x64-windows. Both default to what is present on this machine
# (the VS 2022 BuildTools install and the DropBridge vcpkg); override with
# -CMake / -Vcpkg for a clean environment.
[CmdletBinding()]
param(
    [string]$CMake = $env:CMAKE_EXE,
    [string]$Vcpkg = $env:VCPKG_INSTALLATION_ROOT
)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent

# 1. Locked devourer build copy with the MT7612U backend.
& (Join-Path $PSScriptRoot 'prepare-devourer.ps1')
if ($LASTEXITCODE -ne 0) { throw 'prepare-devourer failed' }

# 2. CMake from the VS 2022 Build Tools when not given.
if (-not $CMake) {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    $vs = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if (-not $vs) { $vs = 'C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools' }
    $CMake = Join-Path $vs 'Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin\cmake.exe'
}
if (-not (Test-Path $CMake)) { throw "CMake not found: set -CMake or CMAKE_EXE ($CMake)" }
$ctest = Join-Path (Split-Path $CMake) 'ctest.exe'

# 3. vcpkg with libusb + pkgconf.
$toolchain = Join-Path $Vcpkg 'scripts\buildsystems\vcpkg.cmake'
$pkgconf = Join-Path $Vcpkg 'installed\x64-windows\tools\pkgconf\pkgconf.exe'
$libusbDll = Join-Path $Vcpkg 'installed\x64-windows\bin\libusb-1.0.dll'
if (-not (Test-Path $toolchain)) { throw "vcpkg toolchain not found: $toolchain" }
if (-not (Test-Path $pkgconf)) { throw "pkgconf not found in vcpkg: $pkgconf (vcpkg install pkgconf:x64-windows)" }

$build = Join-Path $root 'build\radio_mt76x2u'
& $CMake -S $root -B $build -G 'Visual Studio 17 2022' -A x64 `
    "-DCMAKE_TOOLCHAIN_FILE=$toolchain" `
    "-DPKG_CONFIG_EXECUTABLE=$pkgconf" '-DPKG_CONFIG_ARGN='
if ($LASTEXITCODE -ne 0) { throw 'configure failed' }

& $CMake --build $build --config Release --parallel 6 `
    --target nekodrop-radio-mt76x2u mt7612u_profile_test bssid_filter_test peer_telemetry_test
if ($LASTEXITCODE -ne 0) { throw 'compile failed' }

& $ctest --test-dir $build -C Release -R '^(peer_telemetry|mt7612u_profile|bssid_filter)$' --output-on-failure
if ($LASTEXITCODE -ne 0) { throw 'offline tests failed' }

# Runtime needs libusb-1.0.dll next to the exe (vcpkg x64-windows is a shared build).
if (Test-Path $libusbDll) { Copy-Item $libusbDll (Join-Path $build 'Release') -Force }

& (Join-Path $build 'Release\nekodrop-radio-mt76x2u.exe') --check
if ($LASTEXITCODE -ne 0) { throw 'profile check failed' }
Get-ChildItem (Join-Path $build 'Release') -Filter *.exe | Select-Object Name, Length
