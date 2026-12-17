# Builds every part of nekodrop, stages it in build\stage, and makes
# build\nekodrop-<version>-setup.exe with Inno Setup 6 (or a zip without it).
#   radio\    nekodrop-radio.exe (Intel) + Intel firmware, nekodrop-radio-rtl.exe (RTL8852CE),
#             nekodrop-radio-rtw89.exe (RTL8922AE) + Realtek firmware,
#             nekodrop-radio-mt.exe (MT7902) + nekodrop-radio-mtk.exe (MT7922/MT7921/MT7920) + MediaTek firmware
#   awdl\     awdld.exe (winawdl's AWDL daemon, OWL) + wintun.dll
#   nekodrop-airdrop.exe, nekodrop-localsend.exe, nekodrop-mta.exe, nekodrop-quickshare.exe,
#   nekodrop-huaweishare.exe, nekodrop-xiaomi.exe  native Rust protocol workers
#   driver\   the register-proxy UMDF driver package (signed on the target PC)
#   nekodrop.exe (client), nekodrop-service-rs.exe (service), install/uninstall scripts
# -Offline skips the downloads (TAP-Windows) and uses what
# build\downloads already holds.
# -ClientBackend wpf is only for Phase 4 rollback. Never publish its output as Rust.
param([switch]$Offline, [switch]$BundleFirmware, [string]$TapVersion = '9.24.7-I601',
      [ValidateSet('rust','wpf')][string]$ClientBackend = 'rust')
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\toolchain.ps1"
$repo = Split-Path $PSScriptRoot -Parent
$wpf = $ClientBackend -eq 'wpf'
$stageName = if ($wpf) { 'stage-wpf' } else { 'stage' }
$stage = Join-Path "$repo\build" $stageName
if ($wpf -and -not (Test-Path -LiteralPath "$repo\app\client\NekoDrop.csproj" -PathType Leaf)) {
  throw 'This checkout does not contain the Phase 4 WPF rollback client.'
}
$downloads = "$repo\build\downloads"
$tools = Initialize-Toolchain
foreach ($dir in "$repo\build", $stage) {
  if (Test-Path -LiteralPath $dir) {
    $entry = Get-Item -Force -LiteralPath $dir
    if (!$entry.PSIsContainer -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        $entry.FullName -ne [IO.Path]::GetFullPath($dir)) { throw "Unsafe build directory: $dir" }
  }
}
if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
New-Item -ItemType Directory -Force $stage, $downloads | Out-Null

'MT7612U USB radio'
  $usbRoot = "$repo\mt76x2uradio"
  & "$usbRoot\scripts\build-radio-mt76x2u.ps1"
  if ($LASTEXITCODE -ne 0) { throw 'USB radio build failed' }
  New-Item -ItemType Directory -Force "$stage\radio\firmware" | Out-Null
  Copy-Item "$usbRoot\build\radio_mt76x2u\Release\nekodrop-radio-mt76x2u.exe", "$usbRoot\build\radio_mt76x2u\Release\libusb-1.0.dll" "$stage\radio\"
  Copy-Item "$usbRoot\firmware\mt7662.bin", "$usbRoot\firmware\mt7662_rom_patch.bin", "$usbRoot\firmware\LICENCE.ralink" "$stage\radio\firmware\"
  foreach ($fw in @{
    'mt7662.bin' = 'F7E52492F58088CAE50E51A54CCA68E4ABC5B74F7D0B6B731DBB4C04465A94B6'
    'mt7662_rom_patch.bin' = '6F0E871268F6E4D99196D90D89BCC09FE493D010366260A2CFCAA5DD66095F8C'
  }.GetEnumerator()) {
    if ((Get-FileHash "$stage\radio\firmware\$($fw.Key)").Hash -ne $fw.Value) { throw "Firmware hash mismatch: $($fw.Key)" }
  }
  New-Item -ItemType File "$stage\mt7612u-usb-only" | Out-Null

'awdl'
& "$PSScriptRoot\build-awdl.ps1" -MinGW "$repo\third_party\winlibs\mingw64\bin" | Out-Null
New-Item -ItemType Directory -Force "$stage\awdl" | Out-Null
Copy-Item "$repo\third_party\winawdl\build\awdl\awdld.exe", "$repo\third_party\winawdl\deps\wintun\wintun.dll" "$stage\awdl\"

'apple id sign-in (Contacts Only)'
# WirDrop's appleid.exe (64-bit) and appleid-anisette.exe (32-bit, it loads iCloud's
# own AOSKit): the client runs them to sign in to an Apple ID and keep the AirDrop
# certificate fresh. Needs Rust; without it the setting stays off (Everyone only).
$wd = "$repo\third_party\WirDrop"
if ((Get-Command cargo -ErrorAction SilentlyContinue) -and (Test-Path "$wd\Cargo.toml")) {
  & python -I "$PSScriptRoot\patch-appleid.py" $wd
  if ($LASTEXITCODE -ne 0) { throw 'appleid patch failed' }
  Push-Location $wd
  try {
    cargo test --release --locked -q -p wirdrop-appleid aidc::tests::classifies_certificate_connection_failure
    if ($LASTEXITCODE -ne 0) { throw 'appleid certificate transport test failed' }
    cargo test --release --locked -q -p wirdrop-appleid contacts::tests::names_the_mainland_partition
    if ($LASTEXITCODE -ne 0) { throw 'appleid mainland contacts test failed' }
    cargo build --release --locked -q -p wirdrop-appleid
    if ($LASTEXITCODE -ne 0) { throw 'appleid build failed' }
    cargo build --release --locked -q -p wirdrop-appleid-anisette --target i686-pc-windows-msvc
    if ($LASTEXITCODE -ne 0) { throw 'appleid-anisette build failed' }
  } finally { Pop-Location }
  New-Item -ItemType Directory -Force "$stage\appleid" | Out-Null
  Copy-Item "$wd\target\release\appleid.exe", "$wd\target\i686-pc-windows-msvc\release\appleid-anisette.exe", "$wd\LICENSE" "$stage\appleid\"
  # Optional Apple ID Plus helper: same pinned WirDrop source, WebView2 FIDO,
  # standard SMS/device-code fallback and the Windows iCloud 15 client profile;
  # installed but off by default.
  $plus = "$repo\build\appleid-plus"
  if (Test-Path $plus) { Remove-Item -Recurse -Force $plus }
  & python -I "$PSScriptRoot\prepare-appleid-plus.py" $wd $plus
  if ($LASTEXITCODE -ne 0) { throw 'appleid plus prepare failed' }
  Push-Location $plus
  try {
    cargo test --release --ignore-rust-version -q --manifest-path "$plus\crates\appleid\Cargo.toml"
    if ($LASTEXITCODE -ne 0) { throw 'appleid plus tests failed' }
    cargo build --release --ignore-rust-version -q --manifest-path "$plus\crates\appleid\Cargo.toml"
    if ($LASTEXITCODE -ne 0) { throw 'appleid plus build failed' }
    cargo build --release --ignore-rust-version -q --manifest-path "$plus\crates\appleid-anisette\Cargo.toml" --target i686-pc-windows-msvc
    if ($LASTEXITCODE -ne 0) { throw 'appleid plus anisette build failed' }
  } finally { Pop-Location }
  New-Item -ItemType Directory -Force "$stage\appleid-plus" | Out-Null
  Copy-Item "$plus\crates\appleid\target\release\appleid-plus.exe", "$plus\crates\appleid-anisette\target\i686-pc-windows-msvc\release\appleid-anisette.exe", "$wd\LICENSE" "$stage\appleid-plus\"
} else { '  (no Rust or no third_party\WirDrop: Apple ID sign-in left out)' }

# The MT7612U is already bound to WinUSB.

'Explorer context menu (Windows 11 first level)'
$shellBuild = "$repo\build\shellext"
New-Item -ItemType Directory -Force "$shellBuild\pkg\Assets" | Out-Null
& $tools.Cl /nologo /utf-8 /O2 /EHsc /W4 /WX /LD /MT "$repo\app\shellext\shell.cpp" "/Fo$shellBuild\\" "/Fe$shellBuild\nekodrop-shell.dll" `
  /link /DEF:"$repo\app\shellext\shell.def" shell32.lib ole32.lib shlwapi.lib advapi32.lib user32.lib | Out-Null
if ($LASTEXITCODE -ne 0) { throw "context menu DLL build failed ($LASTEXITCODE)" }
Copy-Item "$shellBuild\nekodrop-shell.dll" $stage
Copy-Item "$repo\installer\sparse\AppxManifest.xml" "$shellBuild\pkg\"
Copy-Item "$repo\app\assets\logo150.png" "$shellBuild\pkg\Assets\logo.png"
$makeAppx = Join-Path (Split-Path $tools.SignTool) 'makeappx.exe'
New-Item -ItemType Directory -Force "$stage\shell" | Out-Null
& $makeAppx pack /o /nv /d "$shellBuild\pkg" /p "$stage\shell\nekodrop-shell.msix" | Out-Null
if ($LASTEXITCODE -ne 0) { throw "makeappx failed ($LASTEXITCODE)" }
# install.ps1 signs the package on the target PC with the certificate it makes there.
# signtool loads its signing and APPX libraries as side-by-side assemblies from its own folder.
$sdkBin = Split-Path $tools.SignTool
foreach ($f in 'signtool.exe', 'signtool.exe.manifest', 'mssign32.dll', 'wintrust.dll', 'wintrust.dll.ini',
               'appxsip.dll', 'appxpackaging.dll', 'opcservices.dll',
               'Microsoft.Windows.Build.Signing.mssign32.dll.manifest', 'Microsoft.Windows.Build.Signing.wintrust.dll.manifest',
               'Microsoft.Windows.Build.Appx.AppxSip.dll.manifest', 'Microsoft.Windows.Build.Appx.AppxPackaging.dll.manifest',
               'Microsoft.Windows.Build.Appx.OpcServices.dll.manifest') {
  Copy-Item "$sdkBin\$f" "$stage\shell\"
}


if ($wpf) {
  'WPF rollback client and matching managed plugin host'
  $publishArgs = '--self-contained', 'true', '-p:PublishSingleFile=false', '-p:DebugType=none'
  & dotnet publish "$repo\app\client\NekoDrop.csproj" -c Release -o $stage --nologo -v q @publishArgs
  if ($LASTEXITCODE) { throw 'WPF rollback publish failed' }
  $hostOutput = "$repo\build\publish-plugin-host-wpf"
  & dotnet publish "$repo\app\NekoDrop.PluginHost\NekoDrop.PluginHost.csproj" -c Release -o $hostOutput --nologo -v q @publishArgs
  if ($LASTEXITCODE) { throw 'WPF plugin host publish failed' }
  Copy-Item "$hostOutput\nekodrop-plugin-host.*" $stage -Force
  foreach ($component in 'nekodrop.exe','nekodrop.dll','nekodrop-plugin-host.exe','nekodrop-plugin-host.dll','PresentationFramework.dll','coreclr.dll') {
    if (!(Test-Path -LiteralPath "$stage\$component" -PathType Leaf)) { throw "Missing WPF rollback component: $component" }
  }
} else {
  'Typecheck and build reference UI for workspace tests (not packaged)'
  Push-Location "$repo\ui"
  try {
    if (-not $Offline) {
      & npm.cmd ci --no-audit --no-fund
      if ($LASTEXITCODE) { throw 'UI dependency install failed' }
    }
    & npm.cmd run typecheck
    if ($LASTEXITCODE) { throw 'UI type check failed' }
    & npm.cmd run build
    if ($LASTEXITCODE) { throw 'UI production build failed' }
  } finally { Pop-Location }

}
'Rust service and protocol workers'
$cargo = (Get-Command cargo -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Source)
if (-not $cargo -and (Test-Path "$env:USERPROFILE\.cargo\bin\cargo.exe")) { $cargo = "$env:USERPROFILE\.cargo\bin\cargo.exe" }
if (-not $cargo) { throw 'cargo not found: Rust toolchain is required to build the Rust backend workspace' }
Push-Location "$repo\rust"
try {
  $buildArgs = @('build','--release','--locked','--workspace')
  if ($wpf) { $buildArgs += @('--exclude','nekodrop-desktop','--exclude','nekodrop-plugin-host') }
  else {
    $buildArgs = @('build','--release','--locked','-p','nekodrop-gpui','-p','nekodrop-engine',
                   '-p','nekodrop-plugin-host','-p','nekodrop-huaweishare','-p','nekodrop-flclash-shim')
  }
  & $cargo @buildArgs
  if ($LASTEXITCODE -ne 0) { throw 'Rust backend workspace build failed' }
} finally { Pop-Location }
if ($wpf) {
Copy-Item "$repo\rust\target\release\nekodrop-airdrop.exe" "$stage\nekodrop-airdrop.exe" -Force
Copy-Item "$repo\rust\target\release\nekodrop-flclash-link.exe" "$stage\nekodrop-flclash-link.exe" -Force
Copy-Item "$repo\rust\target\release\nekodrop-cli.exe" "$stage\nekodrop-cli.exe" -Force
Copy-Item "$repo\rust\target\release\nekodrop-service.exe" "$stage\nekodrop-service-rs.exe" -Force
foreach ($protocol in 'localsend', 'mta', 'quickshare', 'huaweishare', 'xiaomi') {
  Copy-Item "$repo\rust\target\release\nekodrop-$protocol.exe" $stage -Force
  & "$stage\nekodrop-$protocol.exe" --selftest
  if ($LASTEXITCODE -ne 0) { throw "Rust nekodrop-$protocol self-test failed" }
}
# The AirDrop engine's identity (Windows CNG) and TLS handshake, offline.
& "$stage\nekodrop-airdrop.exe" --selftest
if ($LASTEXITCODE -ne 0) { throw 'Rust nekodrop-airdrop self-test failed' }
& "$stage\nekodrop-flclash-link.exe" --selftest
if ($LASTEXITCODE -ne 0) { throw 'Rust nekodrop-flclash-link self-test failed' }
& "$stage\nekodrop-service-rs.exe" --selftest
if ($LASTEXITCODE -ne 0) { throw 'Rust nekodrop-service-rs self-test failed' }
& "$stage\nekodrop-cli.exe" selftest
if ($LASTEXITCODE -ne 0) { throw 'Rust nekodrop-cli self-test failed' }
& "$stage\nekodrop-cli.exe" verify-manifests "$repo"
if ($LASTEXITCODE -ne 0) { throw 'Rust nekodrop-cli manifest verification failed' }
} else {
  $release = Join-Path $repo 'rust\target\release'
  foreach ($binary in 'nekodrop-engine.exe','nekodrop-plugin-host.exe','nekodrop-huaweishare.exe') {
    Copy-Item -LiteralPath "$release\$binary" -Destination $stage -Force
  }
  Copy-Item "$release\nekodrop-gpui.exe" "$stage\nekodrop.exe" -Force
  # Exercise the packaged GPUI module CLI, without starting either sign-in
  # helper or writing modules.json into the installer payload.
  if (Test-Path -LiteralPath "$wd\Cargo.toml") {
    foreach ($helper in 'appleid\appleid.exe','appleid-plus\appleid-plus.exe',
                        'appleid\appleid-anisette.exe','appleid-plus\appleid-anisette.exe') {
      if (!(Test-Path -LiteralPath "$stage\$helper" -PathType Leaf)) { throw "Missing $helper" }
    }
    $probe = Join-Path "$repo\build" ("module-probe-" + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $probe | Out-Null
    try {
      Copy-Item -LiteralPath "$stage\nekodrop.exe" -Destination $probe
      foreach ($selection in 'radar','radar,appleidplus','radar') {
        $proc = Start-Process -FilePath "$probe\nekodrop.exe" -WindowStyle Hidden -PassThru -Wait -ArgumentList @('--plugin-op','modules',$selection)
        if ($proc.ExitCode -ne 0) { throw "Module selection failed: $selection ($($proc.ExitCode))" }
        $actual = (Get-Content -LiteralPath "$probe\modules.json" -Raw | ConvertFrom-Json).modules -join ','
        if ($actual -ne $selection) { throw "Module selection: expected $selection, got $actual" }
        "GPUI modules: $actual"
      }
    } finally {
      foreach ($file in 'modules.json','nekodrop.exe') {
        Remove-Item -LiteralPath (Join-Path $probe $file) -Force -ErrorAction SilentlyContinue
      }
      if (!(Get-ChildItem -LiteralPath $probe -Force)) { Remove-Item -LiteralPath $probe }
    }
  }
  Copy-Item "$release\nekodrop-flclash-shim.exe" "$stage\nekodrop-flclash-link.exe" -Force
  foreach ($binary in 'nekodrop-engine.exe','nekodrop-huaweishare.exe') {
    & "$stage\$binary" --selftest
    if ($LASTEXITCODE) { throw "$binary self-test failed" }
  }
  & "$stage\nekodrop-engine.exe" cli verify-manifests "$repo"
  if ($LASTEXITCODE) { throw 'Manifest verification failed' }
  foreach ($managed in 'coreclr.dll','hostfxr.dll','PresentationFramework.dll','nekodrop.dll','nekodrop-plugin-host.dll') {
    if (Test-Path -LiteralPath "$stage\$managed") { throw "Managed desktop artifact in staging: $managed" }
  }
}
Copy-Item "$repo\installer\install.ps1", "$repo\installer\uninstall.ps1", "$repo\installer\setup-tap.ps1",
          "$repo\installer\restore.ps1", "$repo\installer\restore.cmd",
          "$repo\installer\report.ps1", "$repo\installer\report.cmd" $stage
# uninstall.ps1 and setup-tap.ps1 have no self-test: parse them (and the rest)
# under Windows PowerShell 5.1 so a syntax error fails the build (#22).
foreach ($script in 'install.ps1', 'uninstall.ps1', 'setup-tap.ps1', 'restore.ps1', 'report.ps1') {
  & powershell.exe -NoProfile -Command "`$e = `$null; [void][Management.Automation.Language.Parser]::ParseFile('$stage\$script', [ref]`$null, [ref]`$e); if (`$e) { `$e | ForEach-Object { `$_.ToString() }; exit 1 }"
  if ($LASTEXITCODE -ne 0) { throw "$script does not parse" }
}
# Offline installer/rollback/report/uninstall self-tests under Windows PowerShell 5.1
# (no card or admin rights needed).
foreach ($script in 'install.ps1', 'uninstall.ps1', 'restore.ps1', 'report.ps1') {
  & powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$stage\$script" -SelfTest
  if ($LASTEXITCODE -ne 0) { throw "$script self-test failed ($LASTEXITCODE)" }
}

# Refuse packages contaminated by legacy bridge or service outputs.
$legacy = Get-ChildItem -LiteralPath $stage -Recurse -File | Where-Object {
  $_.Name -match '^(python(w|[0-9]+)?\.(exe|dll|zip)|NekoDropService\.(exe|dll))$|\.(py|pyc|pyd)$'
}
if ($legacy) { throw "Legacy runtime in payload: $($legacy.FullName -join ', ')" }
# No station TAP in USB builds.

'licenses'
$intel = if ($env:NEKODROP_INTEL_FIRMWARE_ROOT) { $env:NEKODROP_INTEL_FIRMWARE_ROOT } else { "$repo\third_party\ForbiddenItlwm" }
Copy-Item "$repo\third_party\androp\LICENSE" "$stage\HuaweiShare-LICENSE.txt"
Copy-Item "$repo\third_party\androp\NOTICE.en.md" "$stage\HuaweiShare-NOTICE.md"
New-Item -ItemType Directory -Force "$stage\licenses" | Out-Null
# The USB firmware license is staged with its binaries.
Copy-Item "$repo\third_party\winawdl\LICENSE" "$stage\licenses\winawdl-MIT.txt"
Copy-Item "$repo\third_party\winawdl\awdl\LICENSE" "$stage\licenses\awdld-GPL-3.0.txt"
Copy-Item "$repo\third_party\winawdl\airdrop\LICENSE" "$stage\licenses\airdrop-engine-MIT.txt"
Copy-Item "$repo\LICENSE" "$stage\licenses\nekodrop-GPL-2.0.txt"

Copy-Item "$repo\third_party\winawdl\deps\wintun\LICENSE.txt" "$stage\licenses\wintun.txt"
$devourerLicense = @("$repo\third_party\winawdl\upstream\devourer\LICENSE", "$repo\third_party\winawdl\radio\LICENSE") |
  Where-Object { Test-Path $_ } | Select-Object -First 1
if ($devourerLicense) { Copy-Item $devourerLicense "$stage\licenses\devourer-GPL-2.0.txt" }

$iscc = @("${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe", "$env:LOCALAPPDATA\Programs\Inno Setup 6\ISCC.exe",
          (Get-Command ISCC.exe -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Source)) |
        Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
if ($iscc) {
  $defines = @()
  if ($wpf) { $defines += '/DWpfRollback' }
  & $iscc @defines "$repo\installer\nekodrop.iss" | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "Inno Setup failed ($LASTEXITCODE)" }
  $pattern = if ($wpf) { 'rollback-wpf-*-setup.exe' } else { 'nekodrop-*-setup.exe' }
  Get-ChildItem "$repo\build\$pattern" | Select-Object Name, Length
} else {
  $iss = "$repo\installer\nekodrop.iss"
  $definition = Select-String -LiteralPath $iss -Pattern '^\s*#define\s+AppVersion\s+"([^"]+)"' -CaseSensitive |
    Select-Object -First 1
  if (-not $definition) { throw "Could not parse #define AppVersion from $iss" }
  $appVersion = $definition.Matches[0].Groups[1].Value
  $prefix = if ($wpf) { 'rollback-wpf' } else { 'nekodrop' }
  $zip = "$repo\build\$prefix-$appVersion-windows-x64.zip"
  Compress-Archive "$stage\*" $zip -Force
  "Inno Setup not found: made $zip instead (unzip, then run install.ps1 as administrator)."
}
