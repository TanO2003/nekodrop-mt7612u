# Gated, time-limited MT7612U AirDrop receive test for the nekodrop USB daemon.
#
# It runs nekodrop-radio-mt76x2u.exe (the pipe-v3 radio server) and the proven
# AWDL chain (awdld -> netd -> receiver) that connects to it as a pipe client.
# No TCP bridge: nekodrop's awdld opens \\.\pipe\winawdl-radio directly.
#
# Safety: this is the ONLY script here that drives the radio. It defaults to a
# dry run (no RF). -Run needs the person present (it transmits AWDL frames). It
# verifies the AX200 is Up before starting and again after stopping, refuses to
# run if the AX200 is not Up, never touches the AX200 or any driver, and stops
# itself after -DurationSeconds (default 120). It only ever opens USB 0e8d:7612.
[CmdletBinding()]
param(
# Channel 6 is the only config that received a real iPhone photo in the
# DropBridge trials (44/20 MHz gave RX action=0 and the phone never saw it);
# FixedDiscovery on + default election values was the successful preset. Use
# 44 / 149 only as later retries.
    [ValidateSet(6, 44, 149)][int]$Channel = 6,
    [ValidateRange(30, 300)][int]$DurationSeconds = 120,
    [switch]$Run,
    # The MT experimental shared-slot discovery window; on for the proven preset.
    [bool]$FixedDiscovery = $true,
    # Default election values from the successful DropBridge run.
    [uint32]$ElectionCounter = 100000,
    [uint32]$ElectionMetric = 200,
    # IPC control arm, using the earlier DropBridge user-space host stack.
    [string]$ChainDir = '',
    [string]$Python = '',
    # Native WinAWDL uses Wintun on its dedicated awdl0 interface.
    [switch]$Native,
    [string]$SendFile = '',
    [string]$SendTo = '',
    [switch]$SendOnly,
    [switch]$ListDevices,
    [switch]$BluetoothDiscovery,
    [switch]$LegacyMdns,
    [string]$PeerAddress = ''
)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$build = Join-Path $root 'build\radio_mt76x2u\Release'
$radio = Join-Path $build 'nekodrop-radio-mt76x2u.exe'
$firmware = Join-Path $root 'firmware'
$logs = Join-Path $root ('build\airdrop-test\' + $stamp)
$dataDir = Join-Path $logs 'data'
$received = Join-Path $dataDir 'received'
$keys = Join-Path $dataDir 'keys'
$addrFile = Join-Path $dataDir 'awdl_netd.addr'

if (-not $ChainDir) { $ChainDir = $root }
$awdld = Join-Path $ChainDir 'awdld.exe'
$netd = Join-Path $ChainDir 'awdl_netd.exe'
$receiver = Join-Path $ChainDir 'airdrop\receiver.py'
$required = @($radio, $awdld, $netd, $receiver)
if ($Native) {
    $winawdl = Join-Path (Split-Path $root -Parent) 'third_party\winawdl'
    $nativeBuild = Join-Path $winawdl 'build\awdl'
    $awdld = Join-Path $nativeBuild 'awdld.exe'
    $nativeAirDrop = Join-Path $root 'build\native-airdrop'
    $receiver = Join-Path $nativeAirDrop 'receiver.py'
    $sender = Join-Path $nativeAirDrop 'sender.py'
    $required = @($radio, $awdld, $receiver, $sender, (Join-Path $nativeBuild 'wintun.dll'))
    if ($Run) {
        $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
        if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            throw 'Native mode requires an elevated PowerShell to create the dedicated Wintun awdl0. No radio was started.'
        }
        if (Get-NetAdapter -Name 'awdl0' -ErrorAction SilentlyContinue) {
            throw 'An awdl0 adapter already exists. Refusing to reuse another session.'
        }
    }
}
if ($ListDevices -and (-not $Native -or $SendTo -or $SendFile -or $SendOnly -or $PeerAddress)) {
    throw 'Use -Native -ListDevices without a file or target to show AirDrop devices.'
}
if ($BluetoothDiscovery) {
    if (-not $Native -or (-not $ListDevices -and -not $SendTo)) {
        throw 'BluetoothDiscovery requires a native AirDrop discovery or send test.'
    }
    $required += (Join-Path $root 'build\scripts\airdrop-beacon.ps1')
}
if ($LegacyMdns -and (-not $Native -or (-not $ListDevices -and -not $SendTo))) {
    throw 'LegacyMdns requires a native AirDrop discovery or send test.'
}
if ($SendTo -or $SendFile -or $SendOnly -or $PeerAddress) {
    if (-not $Native -or -not $SendTo.Trim() -or -not $SendFile) {
        throw 'To test PC-to-phone, use -Native, -SendTo and -SendFile together.'
    }
    $SendFile = (Get-Item -LiteralPath $SendFile).FullName
    if (-not (Test-Path -LiteralPath $SendFile -PathType Leaf)) { throw 'SendFile must be a file.' }
}
if ($PeerAddress) {
    $parsedPeer = [Net.IPAddress]::Parse($PeerAddress)
    if (-not $parsedPeer.IsIPv6LinkLocal -or $PeerAddress.Contains('%')) {
        throw 'PeerAddress must be an unscoped link-local IPv6 address from a trusted AirDrop session.'
    }
}

# --- preflight: files, firmware, AX200 Up, exactly one authorized MT7612U -----
foreach ($f in $required) {
    if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { throw "missing: $f (see docs/MT7612U-USB.md)" }
}
foreach ($n in 'mt7662.bin', 'mt7662_rom_patch.bin') {
    if (-not (Test-Path (Join-Path $firmware $n))) { throw "firmware missing: $n (put it in $firmware)" }
}
$firmwareHashes = @{
    'mt7662.bin' = 'f7e52492f58088cae50e51a54cca68e4abc5b74f7d0b6b731dbb4c04465a94b6'
    'mt7662_rom_patch.bin' = '6f0e871268f6e4d99196d90d89bcc09fe493d010366260a2cfcaa5dd66095f8c'
}
foreach ($n in $firmwareHashes.Keys) {
    if ((Get-FileHash -LiteralPath (Join-Path $firmware $n) -Algorithm SHA256).Hash -ne $firmwareHashes[$n]) {
        throw "firmware checksum mismatch: $n"
    }
}
if ([string]::IsNullOrWhiteSpace($Python)) { $Python = 'python' }

function Get-Ax200 {
    [array]$a = Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.InterfaceDescription -match 'AX200' }
    return $a
}
function Assert-Ax200Up([string]$when) {
    [array]$ax = Get-Ax200
    $n = ($ax | Measure-Object).Count
    if ($n -ne 1) { throw "AX200: expected exactly one, found $n ($when)" }
    $row = $ax[0]
    if ($row.Status -ne 'Up') { throw "AX200 is not Up ($when); no automatic recovery will be attempted" }
    Write-Host ("AX200 $when : $($row.Status), $($row.LinkSpeed), driver $($row.DriverVersion)")
    return $row
}

$usb = @(Get-PnpDevice -PresentOnly | Where-Object InstanceId -like 'USB\VID_0E8D&PID_7612\*')
if ($usb.Count -ne 1) { throw "expected exactly one MT7612U (USB\VID_0E8D&PID_7612); found $($usb.Count)" }
$svc = (Get-PnpDeviceProperty -InstanceId $usb[0].InstanceId -KeyName DEVPKEY_Device_Service -ErrorAction SilentlyContinue).Data
if ($usb[0].Status -ne 'OK' -or $svc -ne 'WinUSB') { throw "MT7612U must be OK and bound to WinUSB (status $($usb[0].Status), service $svc)" }
Write-Host "MT7612U: $($usb[0].InstanceId)  status OK  WinUSB"

$axBefore = Assert-Ax200Up 'before'
if ($axBefore.Status -ne 'Up') { throw 'AX200 is not Up; refusing to start (never touch the AX200)' }

# Fail before hardware initialization if another chain owns the shared IPC.
foreach ($port in 49876, 49877, 8771) {
    if (Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue) {
        throw "port $port already in use; refusing to start another chain"
    }
}
if ([IO.Directory]::GetFiles('\\.\pipe\') -contains '\\.\pipe\winawdl-radio') {
    throw 'winawdl-radio pipe already exists; refusing to disturb its owner'
}

& $radio --check | Write-Host
if ($LASTEXITCODE -ne 0) { throw 'the radio --check profile failed' }

if (-not $Run) {
    Write-Host ''
    Write-Host 'Dry run only: no process started, no wireless frame sent.'
    Write-Host "Add -Run (person present) to start. Channel $Channel, stops after $DurationSeconds s."
    Write-Host "radio  : $radio $Channel   [DEVOURER_MT7612U_FW_DIR, NEKO_PARENT_PID]"
    Write-Host "awdld  : $awdld -c $Channel -s 1 -j 400 -v"
    Write-Host ("         env: AWDL_CHANSEQ removed, AWDL_FOLLOW_MASTER_SEQ removed, " +
                "AWDL_FIXED_CHANNEL_DISCOVERY=$(if ($FixedDiscovery) { '1' } else { '(removed)' }), " +
                "AWDL_ELECTION_COUNTER=$ElectionCounter, AWDL_ELECTION_METRIC=$ElectionMetric")
    if ($Native) {
        Write-Host 'host   : dedicated awdl0 (Wintun); administrator required for -Run'
        if ($ListDevices) { Write-Host "discovery: list devices on awdl0 for $DurationSeconds s" }
        if ($SendFile) { Write-Host "sender : $SendFile to '$SendTo' on awdl0, Bluetooth beacon disabled" }
    } else {
        Write-Host "netd   : $netd   [AWDL_NETD_MDNS_PROXY=1]"
    }
    Write-Host "receiver: $Python $receiver --name nekodrop-MT7612U ..."
    Write-Host ''
    Write-Host "Preset: channel $Channel, FixedDiscovery=$FixedDiscovery (the config that received a real iPhone photo)."
    exit 0
}

New-Item -ItemType Directory -Force $logs, $dataDir, $received, $keys | Out-Null
$procs = [ordered]@{}
$failed = $false
$chainUp = $false
$firewallRules = [Collections.Generic.List[string]]::new()
$legacyMdnsPort = 18753

# Clean-stop event the radio opens (Local\NekoMt76x2uRadioStop): set it to stop
# the radio cleanly rather than killing it mid-USB-transfer.
$createdStopEvent = $false
$stopEvent = [Threading.EventWaitHandle]::new($false,
    [Threading.EventResetMode]::ManualReset, 'Local\NekoMt76x2uRadioStop', [ref]$createdStopEvent)
if (-not $createdStopEvent) {
    $stopEvent.Dispose()
    throw 'Another session owns the USB radio stop event.'
}

# Maximum size of any step log. A looping child (the receiver's REPL loop filled
# 123 MB in 70 s) fails the run at this size instead of filling the disk.
$LogCapBytes = 20MB

# Start-Process joins arrays without quoting. Quote for CommandLineToArgvW/CRT
# so paths with spaces, empty values and trailing backslashes survive on PS5.1.
function Join-Arguments([string[]]$Arguments) {
    $quoted = foreach ($argument in $Arguments) {
        $text = [string]$argument
        if ($text -ne '' -and $text -notmatch '[\s"]') { $text }
        else { '"' + (($text -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"' }
    }
    return ($quoted -join ' ')
}

# Starts one step. The argument list is $Arguments, not $Args: $Args is a
# PowerShell automatic variable and silently stayed empty, so no step received
# its arguments (the receiver ran as a REPL, radio and awdld fell back to 44).
function Start-Step([string]$Name, [string]$Exe, [string[]]$Arguments, [hashtable]$EnvVars) {
    $out = Join-Path $logs "$Name.log"; $err = Join-Path $logs "$Name.err"
    # An empty stdin file: a child that wants input gets EOF, never an
    # interactive console (the receiver fell into the Python REPL).
    $stdin = Join-Path $logs "$Name.stdin"
    New-Item -ItemType File -Force $stdin | Out-Null
    $prev = @{}
    foreach ($k in $EnvVars.Keys) {
        $prev[$k] = [Environment]::GetEnvironmentVariable($k, 'Process')
        if ($null -eq $EnvVars[$k]) { Remove-Item "Env:$k" -ErrorAction SilentlyContinue }
        else { [Environment]::SetEnvironmentVariable($k, [string]$EnvVars[$k], 'Process') }
    }
    $opt = @{ FilePath = $Exe; WorkingDirectory = $logs; WindowStyle = 'Hidden'
              RedirectStandardInput = $stdin
              RedirectStandardOutput = $out; RedirectStandardError = $err; PassThru = $true }
    if ($Arguments.Count -gt 0) { $opt.ArgumentList = Join-Arguments $Arguments }
    try { $p = Start-Process @opt; $null = $p.Handle } finally {
        foreach ($k in $prev.Keys) {
            if ($null -eq $prev[$k]) { Remove-Item "Env:$k" -ErrorAction SilentlyContinue }
            else { [Environment]::SetEnvironmentVariable($k, [string]$prev[$k], 'Process') }
        }
    }
    # Record the command line the OS gave the child, so arguments are proven.
    $procs[$Name] = $p
    try { $cim = Get-CimInstance Win32_Process -Filter "ProcessId=$($p.Id)" -ErrorAction Stop }
    catch { $cim = $null }
    "$Name pid=$($p.Id) requested: $Exe $($Arguments -join ' ') | os cmdline: $($cim.CommandLine)" |
        Add-Content -Encoding UTF8 (Join-Path $logs 'commands.txt')
    return $p
}

# Fails when any step log has grown past the cap (a runaway loop).
function Assert-LogsSmall {
    foreach ($f in Get-ChildItem -LiteralPath $logs -File | Where-Object Extension -in '.err', '.log') {
        if ($f.Length -gt $LogCapBytes) { throw "log runaway: $($f.Name) is $([math]::Round($f.Length/1MB)) MB (cap $($LogCapBytes/1MB) MB)" }
    }
}

# The channel a step reports: the first capture group of $Pattern in its logs.
function Get-ReportedChannel([string]$Name, [string]$Pattern) {
    foreach ($ext in 'err', 'log') {
        $f = Join-Path $logs "$Name.$ext"
        if (-not (Test-Path $f)) { continue }
        $m = Select-String -Path $f -Pattern $Pattern -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($m) { return [int]$m.Matches[0].Groups[1].Value }
    }
    return $null
}

function Wait-Ready([string]$Name, [string]$Needle, [int]$Timeout) {
    $log = Join-Path $logs "$Name.log"; $err = Join-Path $logs "$Name.err"
    $deadline = (Get-Date).AddSeconds($Timeout)
    while ((Get-Date) -lt $deadline) {
        Assert-LogsSmall
        if ($procs[$Name].HasExited) { throw "$Name exited ($($procs[$Name].ExitCode)); see $log / $err" }
        foreach ($f in $log, $err) {
            if ((Test-Path $f) -and (Select-String -Path $f -Pattern $Needle -SimpleMatch -Quiet)) { return }
        }
        Start-Sleep -Milliseconds 200
    }
    throw "$Name not ready after ${Timeout}s; see $log / $err"
}

try {
    # The radio (pipe server) must be up and listening before awdld (pipe client) connects.
    Start-Step 'radio' $radio @("$Channel") @{
        NEKO_MT76X2U_LOG_LEVEL = 'info'; DEVOURER_MT7612U_FW_DIR = $firmware
        NEKO_PARENT_PID = [string]$PID; NEKO_MT76X2U_TX_BACKGROUND_PIPE = $null } | Out-Null
    Wait-Ready 'radio' 'listening on \\.\pipe\winawdl-radio' 150
    $radioCh = Get-ReportedChannel 'radio' 'ready on channel (\d+)'
    if ($radioCh -ne $Channel) { throw "radio reports channel $radioCh, expected $Channel (argument not applied)" }
    Write-Host "radio reports channel $radioCh (expected $Channel)"

    if (-not $Native) {
        Start-Step 'netd' $netd @() @{ AWDL_NETD_MDNS_PROXY = '1'; AWDL_NETD_ADDR_FILE = $addrFile } | Out-Null
    }
    # Exactly the DropBridge preset that received a real iPhone photo: fixed
    # channel (AWDL_CHANSEQ removed so OWL does not hop), follow-master off,
    # FixedDiscovery on, default election values; awdld -j 400 keeps TCP merge.
    Start-Step 'awdld' $awdld @('-c', "$Channel", '-s', '1', '-j', '400', '-v') @{
        AWDL_CHANSEQ            = $null
        AWDL_FOLLOW_MASTER_SEQ  = $null
        AWDL_FIXED_CHANNEL_DISCOVERY = $(if ($FixedDiscovery) { '1' } else { $null })
        AWDL_ELECTION_COUNTER   = [string]$ElectionCounter
        AWDL_ELECTION_METRIC    = [string]$ElectionMetric } | Out-Null
    Wait-Ready 'awdld' 'host interface awdl0, index ' 60
    $awdldCh = Get-ReportedChannel 'awdld' 'on channel (\d+)'
    if ($awdldCh -ne $Channel) { throw "awdld reports channel $awdldCh, expected $Channel (argument not applied)" }
    Write-Host "awdld reports channel $awdldCh (expected $Channel)"

    $receiverArgs = @('-u', $receiver, '--name', 'nekodrop-MT7612U', '--outdir', $received, '--keys', $keys)
    if ($Native) {
        # The production installer opens these ports. Scope the USB test
        # rules to the just-created awdl0 and remove them before it vanishes.
        $scope = @{ InterfaceAlias = 'awdl0'; RemoteAddress = 'fe80::/64'
                    Direction = 'Inbound'; Action = 'Allow'; Profile = 'Any' }
        $ports = @(@{ Protocol = 'UDP'; LocalPort = 5353 }, @{ Protocol = 'TCP'; LocalPort = 8771 })
        if ($LegacyMdns) { $ports += @{ Protocol = 'UDP'; LocalPort = $legacyMdnsPort; RemotePort = 5353 } }
        foreach ($port in $ports) {
            $rule = 'NekoDrop-MT7612U-Test-' + [guid]::NewGuid().ToString('N')
            New-NetFirewallRule @scope @port -Name $rule -DisplayName $rule | Out-Null
            $firewallRules.Add($rule)
        }
        $receiverArgs += @('--iface', 'awdl0')
    } else {
        $deadline = (Get-Date).AddSeconds(60)
        while (-not (Test-Path $addrFile) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 250 }
        if (-not (Test-Path $addrFile)) { throw "awdl_netd address file never appeared: $addrFile" }
        $receiverArgs += @('--listen', '127.0.0.1', '--mdns-address-file', $addrFile)
    }
    $airdropEnv = @{ PYTHONUNBUFFERED = '1'; PYTHONIOENCODING = 'utf-8'
                     NEKODROP_IDENTITY = $null; NEKODROP_RECEIVE = $null }
    Start-Step 'receiver' $Python $receiverArgs $airdropEnv | Out-Null
    Wait-Ready 'receiver' 'receiving as' 60

    $chainUp = $true
    Write-Host ''
    if ($ListDevices) {
        $browserArgs = @('-u', $sender, '--iface', 'awdl0', '--list', '--search', "$DurationSeconds")
        if (-not $BluetoothDiscovery) { $browserArgs += '--no-beacon' }
        if ($LegacyMdns) { $browserArgs += @('--legacy-mdns', "$legacyMdnsPort") }
        Start-Step 'browser' $Python $browserArgs $airdropEnv | Out-Null
        Write-Host "Searching awdl0 for AirDrop receivers for $DurationSeconds s."
    } elseif ($SendOnly) {
        Write-Host "Chain up on channel $Channel. Searching for '$SendTo'."
    } else {
        Write-Host "Chain up on channel $Channel. Open AirDrop on the iPhone and send a photo/file to 'nekodrop-MT7612U'."
    }
    if ($SendFile) {
        Write-Host 'For the return transfer, set the iPhone to Everyone for 10 Minutes and confirm the request.'
    }
    Write-Host "Auto-stop in $DurationSeconds s. Received files: $received  Logs: $logs"

    $stopAt = (Get-Date).AddSeconds($DurationSeconds)
    $shownBrowserLines = 0
    while ($ListDevices -or (Get-Date) -lt $stopAt) {
        Assert-LogsSmall
        foreach ($n in @($procs.Keys)) {
            if ($n -notin 'sender', 'browser' -and $procs[$n].HasExited) { throw "$n exited ($($procs[$n].ExitCode)); stopping" }
        }
        if ($ListDevices) {
            $p = $procs['browser']
            $lines = @(Get-Content -LiteralPath (Join-Path $logs 'browser.log') -Encoding UTF8 -ErrorAction SilentlyContinue)
            $lines | Select-Object -Skip $shownBrowserLines | Write-Host
            $shownBrowserLines = $lines.Count
            if ($p.HasExited) {
                if ($p.ExitCode -ne 0) { throw "AirDrop device search exited ($($p.ExitCode))." }
                break
            }
            if ((Get-Date) -ge $stopAt.AddSeconds(40)) { throw 'AirDrop device search exceeded its time limit.' }
        }
        if ($SendFile) {
            $receiverLog = Join-Path $logs 'receiver.log'
            if (-not $procs['sender'] -and ($SendOnly -or
                    (Select-String -LiteralPath $receiverLog -Pattern 'upload \S+: stored .+' -Quiet))) {
                if (-not $SendOnly) { Write-Host "Incoming file saved. Searching for '$SendTo' for the return transfer." }
                $senderArgs = @('-u', $sender, '--iface', 'awdl0',
                    '--to', $SendTo, '--keys', $keys, '--search', '60')
                if (-not $BluetoothDiscovery) { $senderArgs += '--no-beacon' }
                if ($PeerAddress) { $senderArgs += @('--peer', $PeerAddress) }
                if ($LegacyMdns) { $senderArgs += @('--legacy-mdns', "$legacyMdnsPort") }
                Start-Step 'sender' $Python ($senderArgs + @('--', $SendFile)) $airdropEnv | Out-Null
            }
            if ($procs['sender'] -and $procs['sender'].HasExited) { break }
        }
        Start-Sleep -Milliseconds 500
    }
}
catch {
    # Name the failing step and show the tail of its logs, so a failed bring-up
    # is diagnosable from the console alone (not just the swallowed exception).
    $failed = $true
    Write-Host ''
    Write-Host ("BRING-UP FAILED: " + $_.Exception.Message) -ForegroundColor Red
    foreach ($n in @('radio', 'netd', 'awdld', 'receiver', 'sender', 'browser')) {
        foreach ($ext in 'err', 'log') {
            $f = Join-Path $logs "$n.$ext"
            if ((Test-Path $f) -and (Get-Item $f).Length -gt 0) {
                Write-Host "--- $n.$ext (tail) ---"
                Get-Content $f -Tail 8 | ForEach-Object { Write-Host "  $_" }
            }
        }
    }
}
finally {
    Write-Host 'stopping chain...'
    foreach ($rule in $firewallRules) {
        try { Remove-NetFirewallRule -Name $rule -ErrorAction Stop }
        catch { $failed = $true; Write-Warning "Could not remove test firewall rule $rule : $_" }
    }
    # The native AWDL daemon closes Wintun itself when the radio pipe closes.
    $stopEvent.Set() | Out-Null
    if ($procs['radio'] -and -not $procs['radio'].HasExited) { $procs['radio'].WaitForExit(15000) | Out-Null }
    $sendSucceeded = $SendFile -and $procs['sender'] -and $procs['sender'].HasExited -and $procs['sender'].ExitCode -eq 0
    foreach ($n in @('sender', 'browser', 'receiver', 'awdld', 'netd')) {
        $p = $procs[$n]
        if ($Native -and $n -eq 'awdld' -and $p) {
            if (-not $p.WaitForExit(10000)) {
                $failed = $true
                Write-Warning 'Native awdld has not closed awdl0. Leaving its process running for diagnosis.'
            } elseif ($p.ExitCode -ne 0) {
                $failed = $true
                Write-Warning "Native awdld exited with code $($p.ExitCode)."
            }
            continue
        }
        if ($p -and -not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue; $p.WaitForExit(5000) | Out-Null }
    }
    if ($Native -and (Get-NetAdapter -Name 'awdl0' -ErrorAction SilentlyContinue)) {
        $failed = $true
        Write-Warning 'awdl0 is still present after native shutdown.'
    }
    if ($procs['radio'] -and -not $procs['radio'].HasExited) {
        $failed = $true
        Write-Warning 'USB radio has not stopped cleanly; keeping its stop event signaled. Do not force-kill or reset other devices.'
    } else {
        $stopEvent.Dispose()
        if ($procs['radio'] -and $procs['radio'].ExitCode -ne 0) {
            $failed = $true
            Write-Warning "USB radio exited with code $($procs['radio'].ExitCode)."
        }
    }
    Start-Sleep -Milliseconds 500
    $axAfter = Assert-Ax200Up 'after'
    if ($axAfter.DriverVersion -ne $axBefore.DriverVersion -or $axAfter.InterfaceGuid -ne $axBefore.InterfaceGuid) {
        $failed = $true
        Write-Warning 'AX200 identity/driver changed during test; no recovery action attempted.'
    }
    if ($axAfter.Status -ne 'Up') { Write-Warning 'AX200 is not Up after the test — investigate (do not touch AX200 to fix).' }
    Write-Host "received files:"
    $got = @(Get-ChildItem $received -File -Recurse -ErrorAction SilentlyContinue)
    $got | Select-Object Name, Length | Format-Table -AutoSize | Out-String | Write-Host
    Write-Host "logs: $logs"
    if ($failed) { Write-Host 'RESULT: chain startup or shutdown failed; see the logs.'; exit 3 }
    elseif (-not $chainUp) { Write-Host 'RESULT: chain never reported ready.'; exit 3 }
    elseif ($ListDevices) { Write-Host 'RESULT: device search ended; see browser.log.'; exit 0 }
    elseif (-not $SendOnly -and $got.Count -eq 0) { Write-Host 'RESULT: chain was up but no AirDrop file was received.'; exit 4 }
    elseif ($SendFile -and -not $sendSucceeded) { Write-Host 'RESULT: PC-to-phone send not verified; see sender logs.'; exit 5 }
    else {
        if (-not $SendOnly) { Write-Host "RESULT: received $($got.Count) file(s)." }
        if ($SendFile) { Write-Host 'The phone acknowledged the return upload.' }
        exit 0
    }
}
