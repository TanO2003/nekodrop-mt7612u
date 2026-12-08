# Real child-process regression without loading the harness hardware startup.
[CmdletBinding()]
param([string]$Python='python')
$ErrorActionPreference='Stop'
$root=Split-Path $PSScriptRoot -Parent
$logs=Join-Path $root ('build\launcher-test-'+[guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force $logs | Out-Null
$procs=[ordered]@{}
$LogCapBytes=1024
$tokens=$null; $errors=$null
$ast=[System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'Test-AirDropRx.ps1'),[ref]$tokens,[ref]$errors)
if($errors.Count){throw "Harness parse errors: $errors"}
foreach($name in 'Join-Arguments','Start-Step','Assert-LogsSmall','Get-ReportedChannel') {
    $f=@($ast.FindAll({param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name},$true))
    if($f.Count -ne 1){throw "Missing $name"}
    . ([scriptblock]::Create($f[0].Extent.Text))
}
$probe=Join-Path $logs 'probe with spaces.py'
@'
import json, os, sys
print(json.dumps({'argv':sys.argv[1:], 'channel':os.getenv('AWDL_CHANSEQ'), 'follow':os.getenv('AWDL_FOLLOW_MASTER_SEQ'), 'fixed':os.getenv('AWDL_FIXED_CHANNEL_DISCOVERY'), 'stdin':sys.stdin.read()}))
'@ | Set-Content -Encoding ascii $probe
$keys=@('AWDL_CHANSEQ','AWDL_FOLLOW_MASTER_SEQ','AWDL_FIXED_CHANNEL_DISCOVERY')
$previous=@{}
foreach($key in $keys){$previous[$key]=[Environment]::GetEnvironmentVariable($key,'Process')}
try {
    $env:AWDL_CHANSEQ='parent-social'; $env:AWDL_FOLLOW_MASTER_SEQ='parent-follow'
    $env:AWDL_FIXED_CHANNEL_DISCOVERY='parent-fixed'
    $expected=@('6','--name','nekodrop MT7612U','','C:\path with spaces\','quote"inside')
    $p=Start-Step 'probe' $Python (@('-u',$probe)+$expected) @{AWDL_CHANSEQ=$null;AWDL_FOLLOW_MASTER_SEQ=$null;AWDL_FIXED_CHANNEL_DISCOVERY='1'}
    if(-not $p.WaitForExit(10000) -or $p.ExitCode -ne 0){throw 'Child probe failed'}
    $r=Get-Content (Join-Path $logs 'probe.log') -Raw | ConvertFrom-Json
    if(($r.argv | ConvertTo-Json -Compress) -ne ($expected | ConvertTo-Json -Compress)){throw 'Arguments were lost or split'}
    if($null -ne $r.channel -or $null -ne $r.follow -or $r.fixed -ne '1' -or $r.stdin -ne ''){throw 'Environment/stdin mismatch'}
    if($env:AWDL_CHANSEQ -ne 'parent-social' -or $env:AWDL_FOLLOW_MASTER_SEQ -ne 'parent-follow' -or $env:AWDL_FIXED_CHANNEL_DISCOVERY -ne 'parent-fixed'){throw 'Parent environment not restored'}
    Assert-LogsSmall
    'radio: ready on channel 6 width 20 MHz' | Set-Content (Join-Path $logs 'radio.err')
    if((Get-ReportedChannel 'radio' 'ready on channel (\d+)') -ne 6){throw 'Channel parser failed'}
    'x'.PadRight(2048,'x') | Set-Content (Join-Path $logs 'runaway.err')
    $caught=$false
    try { Assert-LogsSmall } catch { if($_.Exception.Message -like 'log runaway:*'){$caught=$true}else{throw} }
    if(-not $caught){throw 'Log cap did not detect oversized stderr'}
    'PASS arguments (spaces/quotes/empty/trailing slash), cleared child switches, restored parent, stdin EOF, channel parser, stderr cap'
} finally {
    foreach($key in $keys){if($null -eq $previous[$key]){Remove-Item "Env:$key" -ErrorAction SilentlyContinue}else{[Environment]::SetEnvironmentVariable($key,$previous[$key],'Process')}}
}
