# Prepare the locked, patched devourer build copy for the MT76x2U radio.
# Clones OpenIPC devourer at the pinned commit (MT7612U support) and applies
# the DropBridge devourer-airbridge patch. Never edits the source checkout.
#
# By default it reuses the DropBridge research checkout on this machine as the
# source and patch origin; override -DevourerSource / -Patch for a clean build.
[CmdletBinding()]
param(
    [string]$DevourerSource = 'https://github.com/OpenIPC/devourer.git',
    [string]$Patch = (Join-Path $PSScriptRoot '..\patches\devourer-airbridge.patch'),
    [string]$Commit = 'd9b5cfcfa01e48ac047a116003cc1370f153aabd'
)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$dst = Join-Path $root 'third_party\devourer-mt76x2u'

if (-not (Test-Path $dst)) {
    & git clone --no-checkout $DevourerSource $dst
    if ($LASTEXITCODE -ne 0) { throw 'devourer clone failed' }
    & git -C $dst config core.autocrlf false
    & git -C $dst checkout --detach $Commit
    if ($LASTEXITCODE -ne 0) { throw 'locked devourer checkout failed' }
}
$head = & git -C $dst rev-parse HEAD
if ($head -ne $Commit) { throw "unexpected devourer base: $head (want $Commit)" }

function Apply-LockedPatch([string]$Path) {
    $ErrorActionPreference = 'Continue'
    & git -C $dst apply --reverse --check $Path 2>$null
    if ($LASTEXITCODE -eq 0) {
        Write-Host "already applied: $([IO.Path]::GetFileName($Path))"
        return
    }
    & git -C $dst apply --check $Path
    if ($LASTEXITCODE -ne 0) { throw "devourer patch conflicts: $Path" }
    & git -C $dst apply $Path
    if ($LASTEXITCODE -ne 0) { throw "devourer patch failed: $Path" }
    Write-Host "applied: $([IO.Path]::GetFileName($Path))"
}
Apply-LockedPatch $Patch
Apply-LockedPatch (Join-Path $root 'patches\devourer-mt7612u-tx-diag.patch')
Write-Host "prepared: $dst ($Commit)"
exit 0
