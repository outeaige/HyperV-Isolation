#requires -Version 5.1
# All storage, timing and DISM commands are local function doubles. No ISO needed.
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$PSModuleAutoLoadingPreference='None'
$script:passed=0
$script:iso='Y'+':\fixture\测试 ISO.iso'
$script:work='Y'+':\private'
$script:root='V'+':\'
$script:request=@{Path=$script:iso; Work=$script:work}

function Assert-MediaFixture([bool]$Condition,[string]$Case) {
    if (-not $Condition) { throw "Windows media test failed ($Case)" }
    $script:passed++
}
function Assert-MediaRejected([string]$Match,[int]$Index=0,[int]$ExpectedCleanup=1) {
    $message=''
    $data=@()
    try { Get-IsolationWindowsMedia @request -ImageIndex $Index | ForEach-Object { $data += $_ } }
    catch { $message=$_.Exception.Message }
    Assert-MediaFixture ($message -match $Match -and $message -notmatch 'private|fixture|sensitive|:\\' -and
        $data.Count -eq 0) "reject without data ($Match)"
    Assert-MediaFixture ($script:f.Dismounts -eq $ExpectedCleanup) "cleanup ($Match)"
}
function Reset-MediaFixture {
    $script:f=@{
        Files=@('efi\boot\bootx64.efi','sources\boot.wim','setup.exe','sources\install.wim')
        Disk=[pscustomobject]@{ImagePath=$script:iso; Attached=$false; DevicePath='fixture-cd'}
        Editions=@(
            [pscustomobject]@{ImageIndex=1; ImageName='Windows 11 家庭版'; Version=[version]'10.0.22000.1'; Architecture=9; InstallationType='Client'; EditionId='Core'}
            [pscustomobject]@{ImageIndex=4; ImageName='Windows 11 Pro'; Version='10.0.26100.1'; Architecture='x64'; InstallationType='Client'; EditionId='Professional'}
        )
        BootArch='AMD64'; Failure=''; Mounts=0; Dismounts=0; Polls=0; Sleeps=0
        Probe=0; Inspected=@(); Calls=@(); ReadyAfter=0; Paths=@()
    }
    $script:request.Path=$script:iso
    $script:request.Work=$script:work
}
function Assert-LocalPath([string]$Path) {
    if ($Path -notin $script:iso,$script:work,($script:work+'\windows-media.log'),($script:iso+'.txt')) {
        throw 'sensitive'
    }
    $script:f.Paths += $Path
}
function Test-Path {
    [CmdletBinding()]
    param([string]$LiteralPath,[string]$PathType)
    if ($LiteralPath -eq $script:iso) { return $PathType -eq 'Leaf' -and $script:f.Failure -ne 'missing' }
    if ($LiteralPath -eq $script:work) { return $PathType -eq 'Container' -and $script:f.Failure -ne 'work' }
    if (-not $LiteralPath.StartsWith($script:root)) { throw 'sensitive' }
    return $LiteralPath.Substring($script:root.Length) -in $script:f.Files
}
function Get-DiskImage {
    [CmdletBinding()]
    param([string]$ImagePath,[string]$StorageType)
    if ($ImagePath -ne $script:iso -or $StorageType -ne 'ISO') { throw 'sensitive' }
    $script:f.Probe++
    if ($script:f.Failure -eq 'probe') { throw 'sensitive' }
    if ($script:f.Probe -gt 1 -and $script:f.Failure -eq 'replaced') {
        return [pscustomobject]@{ImagePath=$script:iso; Attached=$true; DevicePath='other'}
    }
    $script:f.Disk
}
function Mount-DiskImage {
    [CmdletBinding()]
    param([string]$ImagePath,[string]$StorageType,[string]$Access,[switch]$PassThru)
    $script:f.Mounts++
    if ($ImagePath -ne $script:iso -or $StorageType -ne 'ISO' -or $Access -ne 'ReadOnly' -or
        -not $PassThru -or $script:f.Disk.Attached -or $script:f.Failure -eq 'mount') { throw 'sensitive' }
    $script:f.Disk.Attached=$true
    $script:f.Disk
}
function Dismount-DiskImage {
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$ImagePath,[string]$StorageType)
    $script:f.Dismounts++
    if ($ImagePath -ne $script:iso -or $StorageType -ne 'ISO' -or $script:f.Failure -eq 'cleanup') { throw 'sensitive' }
    $script:f.Disk.Attached=$false
}
function Get-Volume {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline)]$DiskImage)
    process {
        if (-not $DiskImage.Attached -or $DiskImage.DevicePath -ne 'fixture-cd') { throw 'sensitive' }
        $script:f.Polls++
        if ($script:f.Polls -le $script:f.ReadyAfter) { throw 'sensitive' }
        if ($script:f.Failure -eq 'multiple') { [pscustomobject]@{DriveLetter='S'} }
        [pscustomobject]@{DriveLetter=[char]'V'}
    }
}
function Start-Sleep([int]$Milliseconds) {
    if ($Milliseconds -lt 1) { throw 'invalid delay' }
    $script:f.Sleeps++
}
function Get-WindowsImage {
    [CmdletBinding()]
    param([string]$ImagePath,[int]$Index,[string]$LogPath,[string]$ScratchDirectory)
    if ($ScratchDirectory -ne $script:work -or $LogPath -ne ($script:work+'\windows-media.log') -or
        $script:f.Failure -eq 'dism') { throw 'sensitive' }
    if ($ImagePath -eq ($script:root+'sources\boot.wim') -and $Index -eq 2) {
        return [pscustomobject]@{ImageIndex=2; Architecture=$script:f.BootArch}
    }
    if ($ImagePath -ne ($script:root+$script:f.Files[3])) { throw 'sensitive' }
    if (-not $PSBoundParameters.ContainsKey('Index')) {
        foreach ($e in $script:f.Editions) { [pscustomobject]@{ImageIndex=$e.ImageIndex} }
        return
    }
    $script:f.Inspected += $Index
    if ($script:f.Failure -eq 'mismatch') { return $script:f.Editions[0] }
    foreach ($e in $script:f.Editions) { if ($e.ImageIndex -eq $Index) { $e } }
}

$source="$PSScriptRoot\..\lib\WindowsMedia.ps1"
$parseErrors=$null
$tree=[Management.Automation.Language.Parser]::ParseFile($source,[ref]$null,[ref]$parseErrors)
Assert-MediaFixture ($parseErrors.Count -eq 0) 'parser'
$tree=$tree.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-IsolationWindowsMedia'},$true)
if (-not $tree) { throw 'Missing ISO validation' }
$allowed=@('Assert-LocalPath','Test-Path','Get-DiskImage','Mount-DiskImage','Dismount-DiskImage','Get-Volume','Start-Sleep','Get-WindowsImage')
foreach ($command in $tree.FindAll({param($node) $node -is [Management.Automation.Language.CommandAst]},$true)) {
    $name=$command.GetCommandName()
    Assert-MediaFixture ($name -in $allowed -and (Get-Command $name).CommandType -eq 'Function') 'unmocked command'
}
foreach ($call in $tree.FindAll({param($node) $node -is [Management.Automation.Language.InvokeMemberExpressionAst]},$true)) {
    Assert-MediaFixture ($call.Member.Value -in 'GetFullPath','GetExtension','Combine','Trim','ToString') 'unexpected method'
}
. $source

Reset-MediaFixture
$script:f.ReadyAfter=2
$list=@(Get-IsolationWindowsMedia @request -ImageIndex 0)
Assert-MediaFixture ($list.Count -eq 2 -and $list[0].Index -eq 1 -and $list[0].Name -eq 'Windows 11 家庭版' -and
    $list[1].Index -eq 4 -and $list[1].Version -eq '10.0.26100.1') 'manual editions and metadata'
Assert-MediaFixture ($script:f.Mounts -eq 1 -and $script:f.Dismounts -eq 1 -and -not $script:f.Disk.Attached) 'temporary ISO'
Assert-MediaFixture ($script:f.Polls -eq 3 -and $script:f.Sleeps -eq 2) 'delayed drive letter'
Assert-MediaFixture ($script:f.Paths.Count -eq 3) 'guard path, work and log'
Reset-MediaFixture
$script:f.Files[3]='sources\install.esd'
$script:f.Disk.Attached=$true
$list=@(Get-IsolationWindowsMedia @request -ImageIndex 4)
Assert-MediaFixture ($list.Count -eq 1 -and $list[0].Name -eq 'Windows 11 Pro' -and
    ($script:f.Inspected -join ',') -eq '4') 'ESD, explicit non-contiguous index'
Assert-MediaFixture ($script:f.Mounts -eq 0 -and $script:f.Dismounts -eq 0 -and $script:f.Disk.Attached) 'retain existing mount'
$script:f.Failure='dism'
Assert-MediaRejected 'DISM' 0 0

foreach ($key in 'missing','work','probe','mount') {
    Reset-MediaFixture
    $script:f.Failure=$key
    Assert-MediaRejected '本机|挂载' 0 0
}
Reset-MediaFixture
$script:request.Path+='.txt'
Assert-MediaRejected '本机' 0 0
Reset-MediaFixture
$script:request.Path='\\fixture\share\install.iso'
Assert-MediaRejected '本机' 0 0
Assert-MediaFixture ($script:f.Probe -eq 0) 'reject nonlocal input before storage API'
Reset-MediaFixture
$script:f.ReadyAfter=100
Assert-MediaRejected '光驱'
Assert-MediaFixture ($script:f.Polls -eq 20) 'bounded volume wait'
Reset-MediaFixture
$script:f.Failure='multiple'
Assert-MediaRejected '光驱'
foreach ($i in 0,1,2,3) {
    Reset-MediaFixture
    $script:f.Files[$i]='absent'
    Assert-MediaRejected '引导|install.wim'
}
foreach ($extra in 'sources\install.esd','sources\install.swm','autounattend.xml','sources\unattend.xml') {
    Reset-MediaFixture
    $script:f.Files+=$extra
    Assert-MediaRejected 'install.wim|应答'
}
Reset-MediaFixture
$script:f.BootArch='ARM64'
Assert-MediaRejected 'boot.wim'
Reset-MediaFixture
$script:f.Editions=@()
Assert-MediaRejected '映像索引'
Reset-MediaFixture
$script:f.Editions[1].ImageIndex=1
Assert-MediaRejected '映像索引'
Reset-MediaFixture
Assert-MediaRejected '不存在' 2
Assert-MediaFixture (-not $script:f.Inspected.Count) 'absent index must not fall back'
Reset-MediaFixture
$script:f.Failure='mismatch'
Assert-MediaRejected '详情' 4
foreach ($case in @(
    @{Architecture='ARM64'}, @{Architecture='x86'}, @{Version='10.0.19045.1'}, @{Version='bad'},
    @{InstallationType='Server'}, @{EditionId='ServerStandard'}, @{ImageName='Windows Server'},
    @{ImageName=('Windows 11 '+[char]27+'hidden')}, @{ImageName='Windows 10 Pro'}
)) {
    Reset-MediaFixture
    foreach ($key in $case.Keys) { $script:f.Editions[1].$key=$case[$key] }
    Assert-MediaRejected '客户端'
}
Reset-MediaFixture
$script:f.Failure='cleanup'
Assert-MediaRejected '卸载'
Reset-MediaFixture
$script:f.Failure='replaced'
Assert-MediaRejected '卸载' 0 0
"PASS Windows media offline ($script:passed assertions, in-memory storage and DISM only)"
