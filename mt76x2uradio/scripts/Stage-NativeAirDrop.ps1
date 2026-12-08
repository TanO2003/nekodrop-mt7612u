# Stage the same AirDrop code as nekodrop's installer for an isolated USB test.
[CmdletBinding()]
param([string]$Python = 'python')
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$repo = Split-Path $root -Parent
$source = Join-Path $repo 'third_party\winawdl\airdrop'
$stage = Join-Path $root 'build\native-airdrop'

New-Item -ItemType Directory -Force $stage | Out-Null
Copy-Item -Path "$source\*.py", "$source\LICENSE" -Destination $stage -Force
Copy-Item -LiteralPath "$repo\installer\nekodrop_identity.py" -Destination $stage -Force
$beaconDir = Join-Path $root 'build\scripts'
New-Item -ItemType Directory -Force $beaconDir | Out-Null
Copy-Item -LiteralPath "$repo\installer\airdrop-beacon.ps1" -Destination $beaconDir -Force
& $Python -I "$repo\scripts\patch-engine.py" $stage
if ($LASTEXITCODE -ne 0) { throw "AirDrop engine patch failed ($LASTEXITCODE)" }

# In this test launcher -SendTo means the full name of the owner's device.
# Screen out partial matches before a sender can issue an AirDrop request.
$sender = Join-Path $stage 'sender.py'
$code = [IO.File]::ReadAllText($sender)
$match = 'wanted.lower() in name.lower()'
if ([regex]::Matches($code, [regex]::Escape($match)).Count -ne 2) {
    throw 'AirDrop sender selection code changed. Check the USB test target matching.'
}
$code = $code.Replace($match, 'device_name(wanted) == device_name(name)')
$code = $code.Replace("def choose(named, wanted):",
    "def device_name(name):`n    return name.replace(chr(0x2019), chr(39)).casefold()`n`n`ndef choose(named, wanted):")
$code = $code.Replace("part of the receiver\'s name, when several answer", "the receiver\'s exact name")
$code = $code.Replace('import http.client', "import http.client`nimport ipaddress")
$code = $code.Replace("parser.add_argument('files', nargs='+'", "parser.add_argument('files', nargs='*'")
$code = $code.Replace("    parser.add_argument('--iface', default=DEFAULT_INTERFACE)",
    "    parser.add_argument('--peer', type=ipaddress.IPv6Address, help='link-local address of the known iPhone')`n" +
    "    parser.add_argument('--list', action='store_true', help='show receivers without sending')`n" +
    "    parser.add_argument('--legacy-mdns', type=int, help='dedicated mDNS query source port')`n" +
    "    parser.add_argument('--iface', default=DEFAULT_INTERFACE)")
$run = @'
    if settings.peer:
        if not settings.peer.is_link_local or settings.peer.scope_id or not settings.to:
            raise SystemExit('--peer requires an unscoped link-local IPv6 address and --to')
        address = str(settings.peer)
        for port in (8770, 8771):
            try:
                name = receiver_name(address, port, scope, context)
            except (Unreachable, Unwilling) as error:
                logging.info('known AWDL peer on port %d: %s', port, error)
                continue
            if name and device_name(name) == device_name(settings.to):
                logging.info('asking %s; accept on the device', name)
                return send(address, port, scope, context, settings.name, files)
        logging.info('known AWDL peer did not confirm the requested name')
        return False
'@
$runStart = "def run(settings, files, context, scope):`n"
$code = $code.Replace("`r`n", "`n")
if (-not $code.Contains($runStart)) { throw 'AirDrop sender entry point changed.' }
$code = $code.Replace($runStart, $runStart + $run.TrimEnd() + "`n")
$code = $code.Replace("    name, (address, port) = choose(named, settings.to)",
    "    if settings.list:`n        logging.info('AirDrop discovery complete: %d named receiver(s), %d mDNS answers', len(named), browser.heard)`n" +
    "        return True`n    name, (address, port) = choose(named, settings.to)")
$code = $code.Replace("    files = outgoing(settings.files)",
    "    if settings.list and (settings.files or settings.peer or settings.to):`n        raise SystemExit('--list takes no files, peer or target name')`n" +
    "    if not settings.list and not settings.files:`n        raise SystemExit('specify a file to send')`n    files = [] if settings.list else outgoing(settings.files)")
$code = $code.Replace("def find_receivers(browser, scope, context, wanted, seconds):",
    "def find_receivers(browser, scope, context, wanted, seconds, settle=True):")
$code = $code.Replace("    while time.monotonic() < deadline:`n        for instance, (address, port) in browser.poll().items():",
    "    next_report = time.monotonic() + 15`n    while time.monotonic() < deadline:`n" +
    "        candidates = browser.poll()`n        if not settle and time.monotonic() >= next_report:`n" +
    "            logging.info('Searching: %d named receiver(s), %d mDNS answers', len(named), browser.heard)`n" +
    "            next_report = time.monotonic() + 15`n        for instance, (address, port) in candidates.items():")
$code = $code.Replace("            deadline = min(deadline, time.monotonic() + SETTLE_SECONDS)",
    "            if settle:`n                deadline = min(deadline, time.monotonic() + SETTLE_SECONDS)")
$code = $code.Replace("named = find_receivers(browser, scope, context, settings.to, settings.search)",
    "named = find_receivers(browser, scope, context, settings.to, settings.search, settle=not settings.list)")
$code = $code.Replace("    browser = mdns.Browser(SERVICE_TYPE, scope)",
    "    browser = mdns.Browser(SERVICE_TYPE, scope)`n" +
    "    if settings.legacy_mdns:`n        browser.use_legacy_query_socket(settings.legacy_mdns)`n        logging.info('mDNS queries use UDP source port %d', settings.legacy_mdns)")
[IO.File]::WriteAllText($sender, $code, [Text.UTF8Encoding]::new($false))
$mdns = Join-Path $stage 'mdns.py'
$code = [IO.File]::ReadAllText($mdns).Replace("`r`n", "`n")
$anchor = "    def poll(self):`n"
$separateSocket = @'
    def use_legacy_query_socket(self, port):
        sock = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
        try:
            sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
            sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_MULTICAST_IF, self.interface_index)
            sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_MULTICAST_HOPS, 255)
            sock.settimeout(QUERY_PERIOD_S)
            sock.bind(('::', port))
        except OSError:
            sock.close()
            raise
        self.sock.close()
        self.sock = sock

'@
if (-not $code.Contains($anchor)) { throw 'AirDrop browser entry point changed.' }
$code = $code.Replace($anchor, $separateSocket.TrimEnd() + "`n`n" + $anchor)
[IO.File]::WriteAllText($mdns, $code, [Text.UTF8Encoding]::new($false))
$engine = Join-Path $stage 'engine.py'
$code = [IO.File]::ReadAllText($engine).Replace("`r`n", "`n")
$anchor = "            browser = mdns.Browser(receiver.SERVICE_TYPE, scope)"
if (-not $code.Contains($anchor)) { throw 'AirDrop engine browser entry point changed.' }
$code = $code.Replace($anchor, $anchor + "`n" +
    "            port = os.environ.get('NEKODROP_AWDL_QUERY_PORT')`n" +
    "            if port:`n                try:`n                    browser.use_legacy_query_socket(int(port))`n" +
    "                except (ValueError, OSError):`n                    browser.close()`n                    raise")
[IO.File]::WriteAllText($engine, $code, [Text.UTF8Encoding]::new($false))
Write-Host "Native USB test engine staged at $stage"
