#requires -Version 5.1
# Exercise the actual New-IsolationRun orchestration, with tiny inert files only.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Work)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$root=Split-Path -Parent $PSScriptRoot
foreach ($unit in 'State','Media','Host','WindowsMedia') { . "$root\lib\$unit.ps1" }
$Work=Resolve-IsolationMediaPath $Work
if (($Work+'\').StartsWith(($root+'\'),[StringComparison]::OrdinalIgnoreCase)) { throw 'External test directory required.' }
$case=Join-Path $Work ('prepare-'+[guid]::NewGuid().ToString('N'))
$source=Join-Path $case 'inputs'
$box=Join-Path $source 'ISO'
[void][IO.Directory]::CreateDirectory($box)
$file=Join-Path $box 'Windows-sample.iso'
[IO.File]::WriteAllText($file,'not a real image')
$hash=(Get-FileHash -LiteralPath $file).Hash
$script:count=0
$script:gates=@()
try { $null=Get-IsolationIsoSource $file; throw 'accepted undersized ISO' }
catch { if ($_.Exception.Message -eq 'accepted undersized ISO') { throw } }
function Assert-Preparation([bool]$Pass,[string]$Name) {
    if (-not $Pass) { throw "Preparation test failed $Name" }
    $script:count++
}
function Write-Host {}
function Write-Warning {}
function Test-IsolationCommands { $script:gates+='Commands' }
function Assert-IsolationNames { $script:gates+='Names' }
function Get-IsolationSpace { 200GB }
function Get-IsolationIsoSource([string]$Path) {
    if ($Path -ne $script:file) { throw 'wrong source' }
    $script:gates+='Source'
    [IO.FileInfo]::new($Path)
}
function Select-IsolationUplink($UplinkName,[switch]$Automatic) { [pscustomobject]@{Id=[guid]::NewGuid()} }
function Select-IsolationSubnet { '10.30.40.0/24' }
function Get-IsolationDependencies($SourceRoot,$Cache,[switch]$AllowDownload) {
    if ($AllowDownload -or $SourceRoot -ne $script:source) { throw 'unexpected network or source' }
    $script:gates+='Cache'
}
function Get-IsolationWindowsMedia($Path,$ImageIndex,$Work) {
    $script:gates+='Inspect'
    if ($Path -eq $script:file -or -not $Path.StartsWith($script:case+'\') -or (Get-FileHash -LiteralPath $Path).Hash -ne $script:hash) {
        throw 'unexpected ISO'
    }
    if ($script:mode -eq 'BadMedia') { throw 'bad media' }
    [pscustomobject]@{Index=3;Name='Sample';Version='11'}
}
function New-IsolationToolsImage($SourceRoot,$Cache,$Work,$OutFile,[int]$ImageIndex) {
    $script:gates+=('Tool'+$ImageIndex)
    if ($script:mode -eq 'BadTool') { throw 'tool failure' }
    if (-not $OutFile.StartsWith($script:case+'\')) { throw 'invalid tool test path' }
    [IO.File]::WriteAllText($OutFile,('fixture '+$ImageIndex))
    (Get-FileHash -LiteralPath $OutFile).Hash
}
function New-IsolationImage($SourceRoot,$Cache,$Work,$OutFile,$NodeUri,$Wan,$Lan,$Client,$Subnet) {
    $script:gates+='Gateway'
    if ($NodeUri -isnot [Security.SecureString] -or -not $OutFile.StartsWith($script:case+'\')) { throw 'invalid test input' }
    if ($script:mode -eq 'BadLink') { throw 'bad link' }
    [IO.File]::WriteAllText($OutFile,'inert gateway marker')
    (Get-FileHash -LiteralPath $OutFile).Hash
}
function Read-Host($Prompt,[switch]$AsSecureString) {
    if ($AsSecureString) {
        $script:gates+='PrivatePrompt'
        return [Security.SecureString]::new()
    }
    if ($script:mode -eq 'Auto' -or $script:mode -eq 'BadLink') { return '3' }
    if ($script:mode -eq 'InvalidChoice') { return '2' }
    ''
}
function Start-Process { throw 'no process' }
function Get-IsolationHost { throw 'no host' }
function Show-IsolationIsoPicker { throw 'no picker' }
function Get-NetRoute { throw 'no network' }
function Mount-DiskImage { throw 'no disks' }

foreach ($mode in 'Auto','Manual','BadMedia','BadTool','BadLink','InvalidChoice','WrongHash','Interrupted') {
    $gates=@()
    $homeDir=Join-Path $case $mode
    [void][IO.Directory]::CreateDirectory($homeDir)
    $pending=Join-Path $homeDir 'pending.txt'
    if ($mode -eq 'Interrupted') { [IO.File]::WriteAllText($pending,'unresolved') }
    $argsForRun=@{Info=[pscustomobject]@{Threads=16;FreeGiB=18;TotalGiB=32};SourceRoot=$source;HomeDir=$homeDir
        WindowsIso='';UplinkName='';Cpu=0;MemoryGB=0;DiskGB=120;ImageIndex=0;Automatic=$true;IsoSha256=$hash}
    if ($mode -eq 'WrongHash') { $argsForRun.IsoSha256='0'*64 }
    $failure=$null; $r=$null
    try { $r=New-IsolationRun @argsForRun } catch { $failure=$_ }
    Assert-Preparation ((Get-FileHash -LiteralPath $file).Hash -eq $hash) "ISO original untouched $mode"
    $saved=Read-IsolationState $homeDir
    if ($mode -in 'Auto','Manual') {
        if ($failure) { throw $failure }
        Assert-Preparation ($saved.Run -eq $r.Run -and $r.Stage -eq 'Prepared' -and $saved.Version -eq 3) 'saved new record'
        Assert-Preparation ($r.Cpu -eq 12 -and $r.StartupGB -eq 8 -and $r.MemoryGB -eq 24 -and $r.DiskGB -eq 120) 'default configuration'
        Assert-Preparation (-not [IO.File]::Exists($pending) -and $r.WindowsHash -eq $hash) 'commit complete'
        $sequence=$gates -join ','
        if ($mode -eq 'Auto') {
            Assert-Preparation ($r.ImageIndex -eq 3 -and $sequence -eq 'Names,Commands,Source,Cache,Inspect,Tool0,Tool3,PrivatePrompt,Gateway') 'authorized partitioning flow'
        } else {
            Assert-Preparation ($r.ImageIndex -eq 0 -and $sequence -eq 'Names,Commands,Source,Cache,Inspect,Tool0,PrivatePrompt,Gateway') 'manual installation flow'
        }
        Test-IsolationMedia $saved (Get-IsolationPaths $homeDir $saved)
    } else {
        Assert-Preparation ($failure -and -not $r -and -not $saved) "no partial activation $mode"
        Assert-Preparation ([IO.Directory]::GetDirectories($homeDir).Count -eq 0) "owned staging files cleaned $mode"
        Assert-Preparation ([IO.File]::Exists($pending) -eq ($mode -eq 'Interrupted')) "unrelated marker retained $mode"
        Assert-Preparation (('PrivatePrompt' -in $gates) -eq ($mode -eq 'BadLink')) "private input delayed $mode"
        if ($mode -in 'WrongHash','Interrupted') { Assert-Preparation ('Inspect' -notin $gates) 'failed closed before image inspection' }
    }
}
Write-Output "PASS preparation and interruption flow ($script:count assertions, fabricated files only)"
