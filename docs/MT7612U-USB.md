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

## Rust and GPUI releases (3.x)

The unified Rust service enumerates only the USB bus for its radio and
requires a started WinUSB device with VID 0E8D and PID 7612. It does not
switch an adapter's driver. With the dongle absent, no PCI card is used
as a fallback. The installer does not install a proxy driver or TAP.

The MT7612U radio speaks radio link v3 to awdld. The service launches
it with 20 MHz bandwidth, disables HE80, and waits up to 150 seconds
for firmware initialization. Automatic channel selection uses channel 6.
Use the service's PinChannel setting to keep channel 44 or 149 instead.
The old Mt76x2uUsb toggle and Mt76x2uChannel setting applied only to 2.x.
The radio accepts a quit command on stdin and watches the service PID.

The transfer measurements above apply to 2.x. The 3.x build checks USB
selection, launch arguments, protocol self-tests and installer contents
without accessing a physical adapter. After upgrading, verify discovery,
send, receive and reconnect with an actual iPhone and dongle.

Prerequisites:

- the MT7612U (`USB\VID_0E8D&PID_7612`) bound to **WinUSB** (use Zadig once),
  not the MediaTek driver;
- the MediaTek firmware `mt7662.bin` + `mt7662_rom_patch.bin` in
  `radio\firmware\` beside the daemon (from linux-firmware; see
  `mt76x2uradio/CMakeLists.txt` and the build script);
- the daemon reads the firmware directory from `DEVOURER_MT7612U_FW_DIR`; the
  service sets it to `radio\firmware` when it spawns the daemon.

## Build

Use a Windows x64 host with the toolchain listed in
[the USB workflow](../.github/workflows/mt7612u-release.yml).
Install libusb and pkgconf for x64-windows via vcpkg. From a clean checkout:

```powershell
.\scripts\fetch-deps.ps1
.\scripts\build-installer.ps1 -ClientBackend rust
.\build\stage\nekodrop-engine.exe service --selftest
.\build\stage\radio\nekodrop-radio-mt76x2u.exe --check
```

The release workflow stamps a four-part version before building.
The Python-based standalone test scripts below are legacy 2.x tooling.
They are not needed by the Rust installer.

## Fork releases

The [MT7612U releases](https://github.com/TanO2003/nekodrop-mt7612u/releases) package
the USB radio, firmware and the regular nekodrop client. Bind the MT7612U
(`0E8D:7612`) to WinUSB before installing. The USB installer skips PCI driver
installation and TAP setup. The USB service always launches the USB radio.
Install a fork release once to switch the client to the fork's update channel.
The client checks the SHA-256 published by GitHub before running an update.

The fork checks upstream `main` every six hours. A clean merge is built on a
Windows runner before it is pushed or released. Scheduled conflicts produce a
warning and list the affected paths in the summary. The build and publish
jobs are skipped. Manual sync fails on conflicts. Select rebuild to build
the checked-out revision without pulling additional changes into the release.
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
