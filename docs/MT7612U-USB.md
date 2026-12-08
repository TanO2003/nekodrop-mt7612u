# MediaTek MT7612U over USB (experimental)

## Local continuation status (2026-12-08)

The tested adapter used WinUSB and was dedicated to AirDrop.
For USB `0E8D:7612` revision `0100`, three consecutive process launches
completed 817, 819 and 817 bulk USB sends on endpoint `0x05`, with zero
transfer errors. The previous `0x04` endpoint failed after a warm open.
The earlier USB transfers used the DropBridge IPC stack as a control.
The elevated native stack subsequently received a complete 284066-byte
PNG from an iPhone. The same native stack subsequently sent a 36-byte
text file back with the phone acknowledging the upload.
Use the isolated USB test on this PC so the AX200 retains Windows' EAP Wi-Fi.

nekodrop can run AirDrop on a MediaTek **MT7612U** (MT76x2) USB adapter instead
of a built-in PCI Wi-Fi card. This is for a machine whose built-in card must
stay on its network while AirDrop runs — for example an Intel AX200 kept on an
802.1X (eduroam-style) Wi-Fi: NekoDrop's normal path takes the built-in card,
which drops that connection, so the MT7612U does AirDrop and the AX200 is never
touched.

## How it differs from the normal (PCI) path

Every other nekodrop radio drives a **PCI** card through the UMDF register proxy
(`driver/regproxy`, a mapped PCI BAR) and NekoDrop's service *takes* that card
from Windows. The MT7612U is a **USB** device, so it uses a separate, self
contained path:

- a new user-mode radio daemon, `radio\nekodrop-radio-mt76x2u.exe`
  (`mt76x2uradio/`), owns the MT7612U through **WinUSB / libusb** (OpenIPC
  devourer's `mt7612u` backend) and speaks nekodrop's **radio link v3** over the
  named pipe `\\.\pipe\winawdl-radio` — the same protocol awdld already uses, so
  awdld, the AirDrop engine and the client are unchanged;
- when the setting is on, the service runs a dedicated launch
  (`Supervisor.LaunchMt76x2uUsbLocked`) that **never** calls `Card.Find`,
  `TakeCard`, the register proxy, the kernel driver, `EnsureTapMac` or the Wi-Fi
  station. No PCI card is enumerated, bound or taken, so a built-in AX200 keeps
  its connection.

AirDrop runs **on demand** (the USB radio has no Wi-Fi station of its own). The
installer, diagnostic report and restore scripts are unchanged — this path owns
no PCI card, so there is nothing for them to give back.

## Turning it on

For a development service build, the USB path defaults to off. Two settings in
`%ProgramData%\nekodrop\service.json`:

```json
{
  "Mt76x2uUsb": true,
  "Mt76x2uChannel": 6
}
```

`Mt76x2uChannel` is the fixed AWDL channel (6, 44 or 149; default 6 — the chip
cannot hop on social-slot deadlines, so it stays on one channel).

Prerequisites:

- the MT7612U (`USB\VID_0E8D&PID_7612`) bound to **WinUSB** (use Zadig once),
  not the MediaTek driver;
- the MediaTek firmware `mt7662.bin` + `mt7662_rom_patch.bin` in
  `radio\firmware\` beside the daemon (from linux-firmware; see
  `mt76x2uradio/CMakeLists.txt` and the build script);
- the daemon reads the firmware directory from `DEVOURER_MT7612U_FW_DIR`; the
  service sets it to `radio\firmware` when it spawns the daemon.

## Build

```powershell
mt76x2uradio\scripts\prepare-devourer.ps1       # locked devourer + MT7612U patch
mt76x2uradio\scripts\build-radio-mt76x2u.ps1    # -> build\radio_mt76x2u\Release
scripts\build-awdl.ps1                         # locked WinAWDL + OWL
mt76x2uradio\scripts\Stage-NativeAirDrop.ps1    # same AirDrop patches as the installer
```

Verify the signed Wintun DLL is staged beside `awdld.exe` and that Python
and OpenSSL are available. From the repo root, run
`mt76x2uradio\scripts\Test-AirDropRx.ps1 -Native` for a read-only preflight.
Add `-Run` from an elevated PowerShell for the bounded hardware test. Use
`-SendTo` with the iPhone's full device name and `-SendFile` with an agreed
test file for the reverse transfer. Native mode uses the dedicated Wintun
`awdl0` interface, temporarily allows link-local AirDrop traffic on it,
and closes it through normal daemon shutdown. To stage the same test for
local use outside the checkout, run `mt76x2uradio\scripts\Package-UsbTest.ps1`
with a new `-Destination` and the build's `-LibusbCopyright` file. Run
`mt76x2uradio\scripts\Test-AirDropRx.ps1 -Native` in the bundle. The
standard installer does not package this USB radio.

## Fork releases

The [MT7612U releases](https://github.com/TanO2003/nekodrop/releases) package
the USB radio, firmware and the regular nekodrop client. Bind the MT7612U
(`0E8D:7612`) to WinUSB before installing. The USB installer skips PCI driver
installation and TAP setup. The USB service always launches the USB radio.
Install a fork release once to switch the client to the fork's update channel.
The client checks the SHA-256 published by GitHub before running an update.

The fork checks upstream `main` every six hours. A clean merge is built on a
Windows runner before it is pushed or released. Merge conflicts fail the job
and keep the last release available. The fork maintains its own workflows.
Releases use the upstream three-part version followed by the workflow run
number. The installer is unsigned.

For the two-way test, set the iPhone to **Everyone for 10 Minutes** before
sending the first file to `nekodrop-MT7612U`. The launcher waits for that
upload to finish before asking the same named iPhone to receive the return
file. Accept the request on the phone and verify the returned file.
Use `-SendOnly` to retry just the return direction. The optional
`-PeerAddress` diagnostic tries a known link-local address from the
phone's earlier AirDrop session and still checks its exact AirDrop name
before requesting a transfer.
Use `-Native -Run -ListDevices` to display discovery results for the
duration of the test without sending files. It uses the dedicated USB AWDL
interface. Bluetooth advertising defaults to off. Add `-BluetoothDiscovery`
to enable the standard nekodrop Bluetooth beacon for that discovery run.
Add `-LegacyMdns` to use a dedicated query source port on `awdl0`,
requesting direct mDNS responses. On the test PC, discovery failed on the
ordinary shared port in repeated runs. With both `-LegacyMdns` and
`-BluetoothDiscovery` on channel 6, the harness discovered the iPhone
and successfully sent the return file.

From the extracted bundle, use these commands in an elevated PowerShell:

```powershell
# Receive for two minutes.
.\mt76x2uradio\scripts\Test-AirDropRx.ps1 -Native -Run

# Send a file to the iPhone, using the complete device name.
.\mt76x2uradio\scripts\Test-AirDropRx.ps1 -Native -Run -SendOnly -LegacyMdns -BluetoothDiscovery -DurationSeconds 185 -SendTo 'My iPhone' -SendFile '.\nekodrop USB test.txt'
```

## Restore the USB device to Windows Wi-Fi

After stopping the USB AirDrop chain, use `Restore-UsbWifi.ps1` from the
same scripts directory. Pass the full MT7612U instance ID to `-InstanceId`
and the saved `netr28ux.inf` in Windows DriverStore to `-VendorInf`. The
default run lists the compatible driver from that INF. With `-Restore`,
an elevated run binds the selected driver only to that USB instance and
checks that Windows starts it as a network adapter. Device Manager can
also select that driver from the compatible list for this specific device.
The read-only selection passed on this PC. The owner chose to keep this
adapter dedicated to AirDrop, so it remains bound to WinUSB.

## Provenance

The chip bring-up, RX loop, hardware-ACK and per-frame OFDM-6M rate are
ported from the DropBridge MT7612U backend (which received a real
iPhone AirDrop on this hardware), driven through OpenIPC devourer's `mt7612u`
backend. DropBridge served radio link v3 over a localhost TCP socket (Dart had
no named-pipe API); this daemon serves the identical framing over an overlapped
named-pipe server so nekodrop's own awdld connects to it. The Windows USB
build uses the background bulk OUT pipe `0x05` by default.
