#requires -Version 5.1
# Isolated in-memory model. No Hyper-V imports, device calls, ACL reads or disk images.
[CmdletBinding()]
param([string]$Work)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$PSModuleAutoLoadingPreference = 'None'
Import-Module "$PSHOME\Modules\Microsoft.PowerShell.Utility\Microsoft.PowerShell.Utility.psd1"
. "$PSScriptRoot\..\lib\State.ps1"
. "$PSScriptRoot\..\lib\Gpu.ps1"
. "$PSScriptRoot\..\lib\Machines.ps1"

. "$PSScriptRoot\..\lib\Lifecycle.ps1"
$script:passed = 0
function Assert-Fixture([bool]$OK, [string]$Case) {
    if (-not $OK) { throw "Machine test failed ($Case)" }
    $script:passed++
}
function Assert-RejectedFixture([scriptblock]$Action, [string]$Reason, [string]$Case) {
    $message = ''
    try { $null = & $Action } catch { $message = $_.Exception.Message }
    Assert-Fixture ($message -match $Reason) "$Case / $message"
}

# File API boundaries. Media and state file I/O have their own test suite.
function Assert-LocalPath([string]$Path) {
    if ($Path -notlike 'fixture/*') { throw 'unexpected fixture path' }
}
function Test-Path($LiteralPath, $PathType) {
    return ($script:f.Vhd -and $script:f.Vhd.Path -eq $LiteralPath)
}
function Get-Acl { throw 'unexpected ACL read' }
function Set-Acl { throw 'unexpected ACL write' }
function Grant-IsolationDvd([string]$Path, $VM) {
    Assert-LocalPath $Path
    $script:f.Grants += $Path
}
function Save-IsolationState([string]$HomeDir, $Record) {
    if ($HomeDir -ne 'fixture' -and $HomeDir -ne $script:retireHome) { throw 'unexpected home' }
    Assert-IsolationState $Record
    if ($script:f.Hold -eq ('Save-' + $Record.Stage)) { throw 'mock persistence failure' }
    if ($script:f.Hold -eq 'Save-GpuId' -and $Record.GpuId -and $Record.GpuStage -eq 'Preparing') { throw 'mock GPU persistence failure' }
    if ($script:f.Hold -eq 'Save-DiskId' -and $Record.DiskId) { throw 'mock disk persistence failure' }
    if ($Record.Stage -eq 'Ready' -and @($script:f.Machines | Where-Object { $_.State -ne 'Running' }).Count) {
        throw 'premature Ready'
    }
    $script:f.Saves += $Record.Stage
    $script:f.SavedDiskId = $Record.DiskId
}
function Test-IsolationMedia($Record, $Paths) {
    $keys = @('Gateway','Tools')
    if ($Record.Stage -ne 'Installed') {
        $keys += 'Windows'
        if ($Record.ImageIndex) { $keys += 'Answer' }
    }
    foreach ($key in $keys) {
        $hash = $key + 'Hash'
        if ($script:f.Media[$Paths.$key] -ne $Record.$hash) { throw 'fixture media mismatch' }
    }
}

# Every virtualization operation is bound to a local function, including getters.
function Get-IsolationUplinks { $script:f.Wan }
function Get-VMSwitch { $script:f.Wan; $script:f.Lans }
function New-VMSwitch($Name, $SwitchType, $Notes) {
    $lan = [pscustomobject]@{Name=$Name; Id=[guid]::NewGuid(); SwitchType=$SwitchType; Notes=$Notes}
    $script:f.Lans += $lan
    return $lan
}
function Get-VM { $script:f.Machines }
function New-VM($Name, $Generation, [switch]$NoVHD, $MemoryStartupBytes, $Path) {
    if (-not $NoVHD -or $Path -ne 'fixture/run') { throw 'expected a diskless new machine' }
    $vm = [pscustomobject]@{
        Name=$Name; Id=[guid]::NewGuid(); Generation=$Generation; State='Off'; Notes=''
        AutomaticCheckpointsEnabled=$true; AutomaticStartAction=''; AutomaticStopAction=''
        CPUUsage=27; MemoryAssigned=6GB; MemoryDemand=5GB; MemoryMinimum=0; MemoryMaximum=0
        MemoryStartup=$MemoryStartupBytes; DynamicMemoryEnabled=$true; ProcessorCount=0; TpmEnabled=$false; Protector=$false
        SecureBoot='Off'; SecureBootTemplate=''; Boot=@(); Partitions=@(); Disks=@(); Dvds=@(); Snapshots=@()
        Com1=[pscustomobject]@{Path=''}
    }
    if ($Generation -eq 1) { $vm.Dvds += [pscustomobject]@{Path=$null} }
    $script:f.Machines += $vm
    $script:f.Adapters += [pscustomobject]@{
        VMId=$vm.Id; Name='Factory'; SwitchName=''; SwitchId=$null; IsManagementOs=$false
    }
    return $vm
}
function Set-VM($VM, $Notes, $AutomaticCheckpointsEnabled, $AutomaticStartAction, $AutomaticStopAction) {
    $VM.Notes = $Notes
    $VM.AutomaticCheckpointsEnabled = $AutomaticCheckpointsEnabled
    $VM.AutomaticStartAction = $AutomaticStartAction
    $VM.AutomaticStopAction = $AutomaticStopAction
}
function Set-VMProcessor($VM,$Count) { $VM.ProcessorCount = $Count }
function Set-VMMemory($VM,$DynamicMemoryEnabled,$StartupBytes,$MinimumBytes,$MaximumBytes,$Buffer) {
    if ($DynamicMemoryEnabled) {
        if ($VM.Name -ne 'HVI-Guest' -or $Buffer -ne 20) { throw 'invalid memory target' }
        $VM.MemoryMinimum=$MinimumBytes; $VM.MemoryMaximum=$MaximumBytes
    }
    $VM.DynamicMemoryEnabled = $DynamicMemoryEnabled
    $VM.MemoryStartup = $StartupBytes
}
function Get-IsolationPipePath($Record) { '\\.\pipe\fixture-' + $Record.Run }
function Get-VMComPort($VM,$Number) {
    if ($Number -ne 1 -or $VM.Generation -ne 1) { throw 'unexpected mock COM port' }
    $VM.Com1
}
function Set-VMComPort($VM,$Number,$Path) {
    $port = Get-VMComPort -VM $VM -Number $Number
    if ($port.Path -or $VM.State -ne 'Off' -or $Path -ne (Get-IsolationPipePath $script:record)) { throw 'unexpected COM write' }
    $port.Path = $Path
}
function Wait-IsolationGateway($Record) {
    $vm = $script:f.Machines[0]
    if ($vm.State -ne 'Running' -or $vm.Com1.Path -ne (Get-IsolationPipePath $Record)) { throw 'unexpected readiness probe' }
    $script:f.Waits++
    switch ($script:f.Hold) {
        'Timeout' { throw 'mock readiness timeout' }
        'GatewayStopped' { $vm.State = 'Off' }
        'DiskSwapWait' { $script:f.Vhd.DiskIdentifier = [guid]::NewGuid() }
        'GuestPaused' { $script:f.Machines[1].State = 'Paused' }
        'ExtraNic' { $script:f.Adapters += $script:f.Adapters[2] }
    }
}
function Get-VMSnapshot($VM) { $VM.Snapshots }
function Get-VMNetworkAdapter($VM,[switch]$All) {
    if ($All) { return $script:f.Adapters }
    $script:f.Adapters | Where-Object { $_.VMId -eq $VM.Id }
}
function Remove-VMNetworkAdapter($VMNetworkAdapter,[switch]$Confirm) {
    if ($VMNetworkAdapter.Name -ne 'Factory' -or $VMNetworkAdapter.SwitchName) { throw 'unexpected adapter removal' }
    $script:f.Adapters = @($script:f.Adapters | Where-Object { $_ -ne $VMNetworkAdapter })
}
function Add-VMNetworkAdapter($VM,$Name,$StaticMacAddress,$SwitchName) {
    $target = @(Get-VMSwitch | Where-Object { $_.Name -eq $SwitchName })
    if ($target.Count -ne 1) { throw 'mock switch mismatch' }
    $script:f.Adapters += [pscustomobject]@{
        VMId=$VM.Id; Name=$Name; MacAddress=$StaticMacAddress; SwitchId=$target[0].Id
        SwitchName=$SwitchName; IsManagementOs=$false; IsLegacy=$false
        DynamicMacAddressEnabled=$false; MacAddressSpoofing='Off'
    }
}
function Get-VMDvdDrive($VM) { $VM.Dvds }
function Set-VMDvdDrive($VMDvdDrive,$Path) { $VMDvdDrive.Path = $Path }
function Add-VMDvdDrive($VM,$Path) { $VM.Dvds += [pscustomobject]@{Path=$Path} }
function Set-VMBios($VM,$StartupOrder) { $VM.Boot = $StartupOrder }
function New-VHD($Path,$SizeBytes,[switch]$Dynamic) {
    if ($script:f.Vhd -or -not $Dynamic -or $Path -ne 'fixture/disk') { throw 'unexpected VHD creation' }
    $script:f.Vhd = [pscustomobject]@{
        Path=$Path; Size=$SizeBytes; FileSize=4MB; VhdFormat='VHDX'; VhdType='Dynamic'
        DiskIdentifier=[guid]::NewGuid(); ParentPath=$null; Attached=$false
    }
    $script:f.Vhd
}
function Get-VHD($Path) {
    if (-not $script:f.Vhd -or $script:f.Vhd.Path -ne $Path) { throw 'unexpected disk metadata read' }
    $script:f.Vhd
}
function Get-VMHardDiskDrive($VM) { $VM.Disks }
function Add-VMHardDiskDrive($VM,$Path) {
    if ($script:f.Vhd.Path -ne $Path -or $script:f.SavedDiskId -ne [string]$script:f.Vhd.DiskIdentifier -or
        $VM.Name -ne 'HVI-Guest' -or $VM.Disks.Count) { throw 'unrecognized or unrecorded VHD' }
    if ($script:f.Hold -eq 'Attach') { throw 'mock attachment interrupted' }
    $VM.Disks += [pscustomobject]@{Path=$Path}
    $script:f.Attachments++
}
function Get-VMSecurity($VM) { $VM }
function Set-VMKeyProtector($VM,[switch]$NewLocalKeyProtector) { $VM.Protector = [bool]$NewLocalKeyProtector }
function Enable-VMTPM($VM) {
    if (-not $VM.Protector) { throw 'missing key protector' }
    $VM.TpmEnabled = $true
}
function Set-VMFirmware($VM,$EnableSecureBoot,$SecureBootTemplate,$BootOrder) {
    if ($EnableSecureBoot) { $VM.SecureBoot = $EnableSecureBoot }
    if ($SecureBootTemplate) { $VM.SecureBootTemplate = $SecureBootTemplate }
    $VM.Boot = $BootOrder
}
function Get-VMFirmware($VM) { $VM }

# Lifecycle boundaries. Never let a failed scenario reach an arbitrary path.
$script:retireHome = ''
$script:retireTarget = ''
function Join-Path($Path,$ChildPath) {
    if ($Path -eq 'fixture/run' -and $ChildPath -cmatch '^GPU-[0-9a-f]{32}\.iso$') { return $Path+'/'+$ChildPath }
    if (-not $script:retireHome -or -not (
        ($Path -eq $script:retireHome -and $ChildPath -eq 'active.json') -or
        ($Path -eq $script:retireTarget -and $ChildPath -eq 'retired.json'))) {
        throw 'unexpected fixture file access'
    }
    [IO.Path]::Combine($Path,$ChildPath)
}
function Write-Host([string]$Message) {}
function Start-VM($VM) {
    if ($VM.Name -eq 'HVI-Guest' -and -not $script:f.Waits) { throw 'guest started before gateway handshake' }
    $script:f.Starts += $VM.Name
    if ($script:f.Hold -ne $VM.Name) { $VM.State = 'Running' }
    if ($script:f.Hold -eq 'GatewayCrash' -and $VM.Name -eq 'HVI-Guest') { $script:f.Machines[0].State = 'Off' }
}
function Stop-VM($VM,[switch]$TurnOff,[switch]$Force,[switch]$Confirm) {
    if ($Force -or [bool]$TurnOff -ne ($VM.Name -eq 'HVI-Gateway')) { throw 'shutdown policy' }
    $script:f.Stops += $VM.Name
    if ($script:f.Hold -ne $VM.Name) { $VM.State = 'Off' }
}
function Remove-VMDvdDrive($VMDvdDrive,[switch]$Confirm) {
    if ($script:f.Hold -eq $VMDvdDrive.Path) { throw 'mock DVD busy' }
    $vm = $script:f.Machines[1]
    $vm.Dvds = @($vm.Dvds | Where-Object { $_ -ne $VMDvdDrive })
}
function Get-IsolationGpuInventory { $script:f.Gpus }
function Get-VMHostPartitionableGpu { throw 'No hardware enumeration in the machine suite' }
function New-IsolationGpuMedia($SourceRoot,$HomeDir,$Paths,$Card,[switch]$BundleLocalDriver) {
    if ($HomeDir -ne 'fixture' -or $Card.Instance -ne 'fixture-gpu') { throw 'unexpected private disc target' }
    if ($script:f.Hold -eq 'GpuBuild') { throw 'mock driver media failure' }
    $id=[guid]::NewGuid().ToString('N')
    [pscustomobject]@{ Id=$id; Hash='e'*64 }
}
function Get-VMGpuPartitionAdapter($VM) { $VM.Partitions }
function Add-VMGpuPartitionAdapter($VM,$InstancePath,[switch]$Passthru) {
    if (-not $Passthru) { throw 'missing GPU identity requirement' }
    if ($script:f.Hold -eq 'GpuAdd') { throw 'mock attach failure' }
    if ($VM.Name -ne 'HVI-Guest' -or $VM.State -ne 'Off' -or $InstancePath -ne 'fixture-gpu') {
        throw 'unexpected GPU assignment'
    }
    $VM.Partitions += [pscustomobject]@{Id=[guid]::NewGuid(); InstancePath=$InstancePath}
    $script:f.GpuAdds++
    $VM.Partitions[-1]
}
function Remove-VMGpuPartitionAdapter($VMGpuPartitionAdapter,[switch]$Confirm) {
    $vm = $script:f.Machines[1]
    if ($vm.Partitions.Count -ne 1 -or $VMGpuPartitionAdapter -ne $vm.Partitions[0]) { throw 'unexpected GPU removal' }
    $vm.Partitions = @()
    $script:f.GpuRemoves++
}
function Remove-VM($VM,[switch]$Force,[switch]$Confirm) {
    if ($VM.State -ne 'Off' -or $script:f.Saves[-1] -ne 'Removing') { throw 'unguarded removal' }
    if ($VM.Name -eq $script:f.Hold) { throw 'mock VM busy' }
    $script:f.Removed += $VM.Name
    $script:f.Adapters = @($script:f.Adapters | Where-Object { $_.VMId -ne $VM.Id })
    $script:f.Machines = @($script:f.Machines | Where-Object { $_ -ne $VM })
}
function Remove-VMSwitch($VMSwitch,[switch]$Confirm) {
    if ($VMSwitch.Name -ne 'HVI-Private' -or $script:f.Adapters.Count) { throw 'unsafe switch removal' }
    if ($VMSwitch.Name -eq $script:f.Hold) { throw 'mock switch busy' }
    $script:f.Removed += $VMSwitch.Name
    $script:f.Lans = @()
}

# Refuse to run the scenarios if a new cmdlet has no local substitute.
foreach ($library in 'Machines','Lifecycle') {
    $parseErrors = $null
    $tree = [Management.Automation.Language.Parser]::ParseFile(
        "$PSScriptRoot\..\lib\$library.ps1", [ref]$null, [ref]$parseErrors)
    if ($parseErrors.Count) { throw 'invalid machine library' }
    foreach ($node in $tree.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] }, $true)) {
        $command = $node.GetCommandName()
        if ($command -in 'Where-Object','Select-Object') { continue }
        if (-not $command -or -not (Get-Command -Name $command -CommandType Function -ErrorAction SilentlyContinue)) {
            throw "Missing in-memory substitute for $command"
        }
    }
}

function New-MachineFixture([int]$Index,[switch]$BeforeProvision) {
    $script:f = @{
        Wan=[pscustomobject]@{Name='outside'; Id=[guid]::NewGuid(); SwitchType='External'; Notes=''}
        Lans=@(); Machines=@(); Adapters=@(); Vhd=$null; Grants=@(); Saves=@(); Waits=0; Attachments=0; SavedDiskId=''
        Gpus=@(); GpuAdds=0; GpuRemoves=0; Removed=@(); Hold=''; Starts=@(); Stops=@()
        Media=@{'fixture/gateway'='a'*64; 'fixture/windows'='b'*64; 'fixture/tools'='c'*64; 'fixture/setup'='d'*64}
    }
    $script:paths = [pscustomobject]@{
        Dir='fixture/run'; Disk='fixture/disk'; Gateway='fixture/gateway'
        Windows='fixture/windows'; Answer='fixture/setup'; Tools='fixture/tools'
    }
    $script:record = New-IsolationIdentity ([string]$script:f.Wan.Id) 6 12 120 $Index '10.200.40.0/24'
    foreach ($key in 'Gateway','Windows','Tools','Answer') {
        $field = $key + 'Hash'
        $script:record.$field = $script:f.Media[$script:paths.$key]
    }
    Assert-IsolationState $script:record
    Assert-IsolationNames
    if ($BeforeProvision) { return }
    Initialize-IsolationMachines $script:record $script:paths 'fixture'
    Assert-IsolationTopology $script:record $script:paths
}

# Old installations are read exactly as recorded, with their prior static memory.
New-MachineFixture 0 -BeforeProvision
$record.Version=2
foreach ($name in 'StartupGB','GpuStage','GpuKey','GpuHash','GpuDisc') { $record.PSObject.Properties.Remove($name) }
Initialize-IsolationMachines $record $paths 'fixture'
Assert-IsolationTopology $record $paths
Assert-Fixture ($script:f.Machines[1].MemoryStartup -eq 12GB -and -not $script:f.Machines[1].DynamicMemoryEnabled) '0.2 record stays fixed'
$record.Stage='Installed'
Assert-RejectedFixture { Set-IsolationGpu $record $paths 'fixture' $true } '旧版' 'legacy GPU upgrade refused'

foreach ($index in 0,3) {
    New-MachineFixture $index
    $gw = $script:f.Machines[0]
    $guest = $script:f.Machines[1]
    $lan = $script:f.Lans[0]
    $aux = if ($index) { $paths.Answer } else { $paths.Tools }
    Assert-Fixture ($record.Stage -eq 'Wired' -and ($script:f.Saves -join ',') -eq 'Prepared,Prepared,Prepared,Prepared,Wired') 'checkpointed provisioning'
    Assert-Fixture ($script:f.Lans.Count -eq 1 -and $lan.SwitchType -eq 'Private' -and $lan.Id -eq $record.SwitchId) 'private switch'
    Assert-Fixture ($script:f.Machines.Count -eq 2 -and $gw.Generation -eq 1 -and $guest.Generation -eq 2) 'generations'
    Assert-Fixture ($gw.ProcessorCount -eq 2 -and $gw.MemoryStartup -eq 1536MB -and -not $gw.DynamicMemoryEnabled) 'gateway sizing'
    Assert-Fixture ($guest.ProcessorCount -eq 6 -and $guest.MemoryStartup -eq 8GB -and $guest.DynamicMemoryEnabled -and
        $guest.MemoryMinimum -eq 4GB -and $guest.MemoryMaximum -eq 12GB) 'guest sizing'
    Assert-Fixture ($gw.Com1.Path -eq (Get-IsolationPipePath $record) -and -not $guest.Com1.Path) 'dedicated gateway serial path'
    Assert-Fixture ($gw.Disks.Count -eq 0 -and $gw.Boot[0] -eq 'CD' -and $gw.Dvds[0].Path -eq $paths.Gateway) 'RAM gateway'
    Assert-Fixture ($guest.TpmEnabled -and $guest.Protector -and $guest.SecureBoot -eq 'On' -and $guest.SecureBootTemplate -eq 'MicrosoftWindows') 'TPM and secure boot'
    Assert-Fixture ($guest.Disks.Count -eq 1 -and $script:f.Vhd.Size -eq 120GB -and $script:f.Vhd.VhdType -eq 'Dynamic' -and
        $script:f.Attachments -eq 1 -and $record.DiskId -eq [string]$script:f.Vhd.DiskIdentifier) 'new dynamic disk'
    Assert-Fixture ($guest.Boot.Count -eq 2 -and $guest.Boot[0].Path -eq $paths.Disk -and $guest.Boot[1].Path -eq $paths.Windows) 'boot order'
    Assert-Fixture ($guest.Dvds.Count -eq 2 -and $guest.Dvds[1].Path -eq $aux -and $script:f.Grants.Count -eq 3) 'installer and auxiliary media'
    Assert-Fixture ($script:f.Adapters.Count -eq 3 -and $script:f.Adapters[0].SwitchId -eq $record.UplinkId -and
        $script:f.Adapters[1].SwitchId -eq $record.SwitchId -and $script:f.Adapters[2].SwitchId -eq $record.SwitchId) 'dual gateway and private guest'
    Assert-RejectedFixture { Assert-IsolationNames } '名称已占用' 'reject name collision'
    Assert-RejectedFixture { Initialize-IsolationMachines $record $paths 'fixture' } '准备阶段' 'no reprovision when wired'

    # Simulate interruption after VM identities were saved, before the Wired transition.
    $record.Stage = 'Prepared'
    Initialize-IsolationMachines $record $paths 'fixture'
    Assert-IsolationTopology $record $paths
    Assert-Fixture ($script:f.Machines.Count -eq 2 -and $script:f.Lans.Count -eq 1 -and
        $script:f.Adapters.Count -eq 3 -and $script:f.Grants.Count -eq 3) 'resume without duplicate resources'
}

$topology = { Assert-IsolationTopology $record $paths }
$client = $script:f.Adapters[2]
$baseNics = $script:f.Adapters
$script:f.Adapters += $client
Assert-RejectedFixture $topology '网卡数量' 'extra guest NIC'
$script:f.Adapters = $baseNics + [pscustomobject]@{SwitchId=$lan.Id; VMId=[guid]::NewGuid(); IsManagementOs=$false}
Assert-RejectedFixture $topology '外部成员' 'third machine attached to private switch'
$script:f.Adapters = $baseNics + [pscustomobject]@{SwitchId=$lan.Id; VMId=$guest.Id; IsManagementOs=$true}
Assert-RejectedFixture $topology '外部成员' 'management adapter on private switch'
$script:f.Adapters = $baseNics
$client.SwitchId = $script:f.Wan.Id
Assert-RejectedFixture $topology '网卡连接' 'guest moved to uplink'
$client.SwitchId = $lan.Id
$client.MacAddressSpoofing = 'On'
Assert-RejectedFixture $topology '网卡连接' 'MAC spoofing'
$client.MacAddressSpoofing = 'Off'
$client.MacAddress = $record.Lan
Assert-RejectedFixture $topology '网卡连接' 'wrong static address'
$client.MacAddress = $record.Client
$lan.SwitchType = 'Internal'
Assert-RejectedFixture $topology '私有类型' 'private switch changed'
$lan.SwitchType = 'Private'
foreach ($key in 'GatewayId','GuestId','SwitchId','UplinkId') {
    $saved = $record.$key
    $record.$key = [guid]::NewGuid().ToString()
    Assert-RejectedFixture $topology '身份|上联|外部成员' "wrong $key"
    if ($key -ne 'UplinkId') {
        $role = $key -replace 'Id$',''
        Assert-RejectedFixture { Get-IsolationResource $record $role } '身份' "do not adopt $role by name"
    }
    $record.$key = $saved
}
$record.GuestId = $record.GatewayId
Assert-RejectedFixture { Assert-IsolationState $record } '身份' 'duplicate ID'
$record.GuestId = [string]$guest.Id
$notes = $guest.Notes
$guest.Notes = 'other'
Assert-RejectedFixture $topology '身份' 'changed owner tag'
$guest.Notes = $notes
$guest.Disks += [pscustomobject]@{Path='fixture/extra'}
Assert-RejectedFixture $topology '来宾磁盘' 'extra guest disk'
$guest.Disks = @($script:f.Vhd)
$gw.Disks = @($script:f.Vhd)
Assert-RejectedFixture $topology '网关应当无硬盘' 'gateway disk'
$gw.Disks = @()
$guest.Dvds[0].Path = 'fixture/replaced'
Assert-RejectedFixture $topology '光驱介质' 'installer DVD swapped'
$guest.Dvds[0].Path = $paths.Windows
$script:f.Media[$paths.Gateway] = 'f' * 64
Assert-RejectedFixture $topology 'fixture media mismatch' 'gateway image changed at same path'
$script:f.Media[$paths.Gateway] = $record.GatewayHash
$guest.TpmEnabled = $false
Assert-RejectedFixture $topology '安全启动' 'TPM disabled'
$guest.TpmEnabled = $true
$guest.SecureBoot = 'Off'
Assert-RejectedFixture $topology '安全启动' 'secure boot disabled'
$guest.SecureBoot = 'On'
$guest.SecureBootTemplate = 'MicrosoftUEFICertificateAuthority'
Assert-RejectedFixture $topology '模板' 'incorrect secure boot trust store'
$guest.SecureBootTemplate = 'Microsoft Windows'
Assert-IsolationTopology $record $paths
$gw.Com1.Path = '\\.\pipe\unrelated'
Assert-RejectedFixture $topology 'COM1' 'foreign named pipe'
$gw.Com1.Path = Get-IsolationPipePath $record
foreach ($vm in $gw,$guest) {
    $vm.ProcessorCount++
    Assert-RejectedFixture $topology '处理器' 'processor count drift'
    $vm.ProcessorCount--
    $vm.MemoryStartup += 1GB
    Assert-RejectedFixture $topology '内存' 'startup memory drift'
    $vm.MemoryStartup -= 1GB
    $vm.DynamicMemoryEnabled = -not $vm.DynamicMemoryEnabled
    Assert-RejectedFixture $topology '内存' 'changed memory mode'
    $vm.DynamicMemoryEnabled = -not $vm.DynamicMemoryEnabled
    if ($vm.Generation -eq 2) {
        $vm.MemoryMaximum+=1GB
        Assert-RejectedFixture $topology '内存' 'changed dynamic upper bound'
        $vm.MemoryMaximum-=1GB
        $vm.MemoryMinimum-=1GB
        Assert-RejectedFixture $topology '内存' 'changed dynamic lower bound'
        $vm.MemoryMinimum+=1GB
    }
    $vm.AutomaticStopAction = 'Save'
    Assert-RejectedFixture $topology '自动启停' 'unsafe automatic stop policy'
    $vm.AutomaticStopAction = 'ShutDown'
}
$disk = $script:f.Vhd
foreach ($bad in @(
        @{Key='VhdFormat';Value='VHD'}, @{Key='VhdType';Value='Fixed'}, @{Key='Size';Value=64GB},
        @{Key='ParentPath';Value='fixture/base'}, @{Key='DiskIdentifier';Value=[guid]::Empty},
        @{Key='DiskIdentifier';Value='not-a-guid'}, @{Key='DiskIdentifier';Value=[guid]::NewGuid()})) {
    $key = $bad.Key
    $saved = $disk.$key
    $disk.$key = $bad.Value
    Assert-RejectedFixture $topology '来宾磁盘' "reject incorrect $key"
    $disk.$key = $saved
}
$script:f.Vhd = $null
Assert-RejectedFixture $topology '磁盘缺失' 'recorded VHD removed'
$script:f.Vhd = $disk
$gw.Snapshots = @('checkpoint')
Assert-RejectedFixture $topology '检查点' 'unexpected checkpoint'
$gw.Snapshots = @()
$record.Stage = 'Installed'
Assert-RejectedFixture $topology '光驱数量' 'setup media left mounted'
$guest.Dvds = @([pscustomobject]@{Path=$paths.Tools})
Assert-IsolationState $record
Assert-IsolationTopology $record $paths

# A disconnected adapter is disposable only immediately after New-VM.
$record.Stage = 'Prepared'
$client.Name = 'Unrecognized'
$client.SwitchName = ''
$client.SwitchId = $null
Assert-RejectedFixture { Initialize-IsolationMachines $record $paths 'fixture' } '未预期的网卡' 'unknown disconnected adapter on resume'
Assert-Fixture ($script:f.Adapters.Count -eq 3 -and $script:f.Adapters[2].Name -eq 'Unrecognized') 'retain unknown adapter'

# A power loss after New-VHD must not lead to adoption by path or creation of a second disk.
$provision = { Initialize-IsolationMachines $record $paths 'fixture' }
New-MachineFixture 0 -BeforeProvision
$script:f.Hold = 'Save-DiskId'
Assert-RejectedFixture $provision 'disk persistence failure' 'could not save new disk identity'
Assert-Fixture (-not $record.DiskId -and $script:f.Vhd -and -not $script:f.Attachments) 'unrecorded disk never attached'
$script:f.Hold = ''
Assert-RejectedFixture $provision '未登记' 'unknown disk left intact after failed persistence'

New-MachineFixture 3 -BeforeProvision
$script:f.Hold = 'Attach'
Assert-RejectedFixture $provision 'mock attachment interrupted' 'abort between disk persistence and attachment'
$savedDisk = $record.DiskId
Assert-Fixture ($record.Stage -eq 'Prepared' -and $savedDisk -and $script:f.SavedDiskId -eq $savedDisk -and
    $script:f.Attachments -eq 0) 'disk identity persisted before attachment'
$script:f.Hold = ''
$record.DiskId = ''
Assert-RejectedFixture $provision '未登记' 'no adoption of unattached unrecorded file'
$record.DiskId = $savedDisk
$disk = $script:f.Vhd
$script:f.Vhd = $null
Assert-RejectedFixture $provision '磁盘缺失' 'never recreate a missing recorded disk'
$script:f.Vhd = $disk
$disk.DiskIdentifier = [guid]::NewGuid()
Assert-RejectedFixture $provision '磁盘身份不符' 'same path replacement before attach'
$disk.DiskIdentifier = [guid]$savedDisk
$disk.Attached = $true
Assert-RejectedFixture $provision '其他位置' 'never attach a disk already in use'
$disk.Attached = $false
$gw = $script:f.Machines[0]
$gw.Com1.Path = '\\.\pipe\unrelated'
Assert-RejectedFixture $provision 'COM1' 'do not overwrite foreign pipe on resume'
Assert-Fixture ($gw.Com1.Path -eq '\\.\pipe\unrelated') 'foreign pipe unchanged'
$gw.Com1.Path = Get-IsolationPipePath $record
$script:f.Hold = 'Save-Wired'
Assert-RejectedFixture $provision 'mock persistence failure' 'interrupted before recording Wired'
Assert-Fixture ($record.Stage -eq 'Prepared' -and $script:f.Attachments -eq 1) 'retry incomplete Wiring with attached disk'
$script:f.Hold = ''
& $provision
Assert-Fixture ($script:f.Attachments -eq 1 -and $record.DiskId -eq $savedDisk -and $record.Stage -eq 'Wired') 'safe VHD reattachment'

# Early rollback does not require a disk that was never created. Stop before any file I/O.
New-MachineFixture 0 -BeforeProvision
$script:f.Vhd = [pscustomobject]@{Path=$paths.Disk}
Assert-RejectedFixture $provision '未登记' 'preexisting disk on first run'
$script:f.Vhd = $null
$script:f.Hold = 'HVI-Private'
Assert-RejectedFixture { Remove-IsolationRun $record $paths 'fixture' } 'mock switch busy' 'early removal before disk creation'
Assert-Fixture (($script:f.Removed -join ',') -eq 'HVI-Guest,HVI-Gateway' -and -not $record.DiskId) 'early rollback preserves outside resources'

# Failures before or during guest power-on must never unlock Finish.
$start = { Start-IsolationPair $record $paths 'fixture' }
$finish = { Complete-IsolationSetup $record $paths 'fixture' }
foreach ($scenario in @(
        @{Hold='Timeout';Error='mock readiness timeout'}, @{Hold='GatewayStopped';Error='网关已停止'},
        @{Hold='DiskSwapWait';Error='磁盘身份不符'}, @{Hold='ExtraNic';Error='网卡数量'},
        @{Hold='GuestPaused';Error='来宾状态'}, @{Hold='HVI-Guest';Error='来宾未进入'},
        @{Hold='GatewayCrash';Error='网关已停止'}, @{Hold='Save-Ready';Error='mock persistence failure'})) {
    New-MachineFixture 0
    $script:f.Hold = $scenario.Hold
    Assert-RejectedFixture $start $scenario.Error "start failure $($scenario.Hold)"
    Assert-Fixture ($record.Stage -eq 'Wired' -and $script:f.Saves[-1] -eq 'Wired' -and $script:f.Waits -eq 1) 'no premature Ready'
    Assert-RejectedFixture $finish '安装' 'no Finish after failed start'
    if ($scenario.Hold -notin 'HVI-Guest','GatewayCrash','Save-Ready') {
        Assert-Fixture (($script:f.Starts -join ',') -eq 'HVI-Gateway') 'no guest power-on after failed gateway checks'
    }
}
$script:f.Hold = ''
& $start
Assert-Fixture ($record.Stage -eq 'Ready' -and $script:f.Starts.Count -eq 2 -and $script:f.Waits -eq 2) 'retry Ready without duplicate starts'
$gw = $script:f.Machines[0]
$gw.Snapshots = @('checkpoint')
Assert-RejectedFixture { Stop-IsolationPair $record } '检查点' 'no hard stop on a gateway with snapshots'
Assert-Fixture ($gw.State -eq 'Running') 'gateway not cut off unexpectedly'
$gw.Snapshots = @()
$script:f.Hold = 'HVI-Gateway'
Assert-RejectedFixture { Stop-IsolationPair $record } '仍未关闭' 'gateway shutdown did not complete'

foreach ($index in 0,3) {
    New-MachineFixture $index
    $guest = $script:f.Machines[1]
    $gw = $script:f.Machines[0]
    $start = { Start-IsolationPair $record $paths 'fixture' }
    $finish = { Complete-IsolationSetup $record $paths 'fixture' }
    $gpuOn = { Set-IsolationGpu $record $paths 'fixture' $true }
    $gpuOff = { Set-IsolationGpu $record $paths 'fixture' $false }
    $remove = { Remove-IsolationRun $record $paths 'fixture' }

    Assert-RejectedFixture $finish '安装' 'reject early Finish'
    Assert-RejectedFixture $gpuOn '安装' 'reject early GPU'
    $script:f.Hold = 'HVI-Gateway'
    Assert-RejectedFixture $start '网关未进入' 'gateway start failed'
    Assert-Fixture ($record.Stage -eq 'Wired' -and $script:f.Waits -eq 0) 'no wait or Ready on failed power-on'
    Assert-Fixture ($guest.State -eq 'Off' -and ($script:f.Starts -join ',') -eq 'HVI-Gateway') 'no guest after failed gateway'
    $script:f.Starts = @()
    $script:f.Hold = ''
    & $start
    & $start
    Assert-Fixture (($script:f.Starts -join ',') -eq 'HVI-Gateway,HVI-Guest' -and $record.Stage -eq 'Ready') 'ordered, repeatable start'
    Assert-Fixture ($script:f.Waits -eq 2) 'recheck a running gateway on every Start'
    $status = Get-IsolationStatus $record $paths
    Assert-Fixture ($status.Guest -eq 'Running' -and $status.Gateway -eq 'Running' -and
        $status.TopologyAndMediaChecked -and -not $status.EgressVerified -and -not $status.WindowsInstallVerified -and
        -not $status.GpuWorkloadVerified) 'status boundaries'
    Assert-Fixture ($status.DynamicMemory -and $status.AssignedMiB -eq 6144 -and $status.DemandMiB -eq 5120 -and
        $status.DiskLimitGiB -eq 120 -and $status.CpuUsagePercent -eq 27) 'reported live counters'
    Assert-RejectedFixture $finish '关机' 'reject live Finish'
    Assert-RejectedFixture $remove '关机' 'reject live removal'
    $script:f.Hold = 'HVI-Guest'
    Assert-RejectedFixture { Stop-IsolationPair $record } '关机' 'guest ignored shutdown'
    Assert-Fixture ($gw.State -eq 'Running' -and $guest.State -eq 'Running') 'retain gateway during failed shutdown'
    $script:f.Stops = @()
    $script:f.Hold = ''
    Stop-IsolationPair $record
    Stop-IsolationPair $record
    Assert-Fixture (($script:f.Stops -join ',') -eq 'HVI-Guest,HVI-Gateway') 'ordered shutdown with no guest power cut'
    Assert-RejectedFixture $finish '不足 1 GiB' 'block finishing an obviously blank dynamic disk'
    Assert-Fixture ($record.Stage -eq 'Ready' -and $guest.Dvds.Count -eq 2) 'keep installation media after premature Finish'
    $script:f.Vhd.FileSize=16GB
    $script:f.Vhd.DiskIdentifier = [guid]::NewGuid()
    Assert-RejectedFixture $finish '磁盘身份不符' 'disk swap before Finish'
    $script:f.Vhd.DiskIdentifier = [guid]$record.DiskId
    $script:f.Hold = 'Save-Finishing'
    Assert-RejectedFixture $finish 'mock persistence failure' 'interrupted before Finish'
    Assert-Fixture ($record.Stage -eq 'Ready' -and $guest.Dvds.Count -eq 2) 'no media changes before durable Finishing'
    $script:f.Hold = ''
    if ($index) {
        $script:f.Hold = $paths.Answer
        Assert-RejectedFixture $finish 'mock DVD busy' 'interrupted Finish'
        Assert-Fixture ($record.Stage -eq 'Finishing' -and $script:f.Saves[-1] -eq 'Finishing' -and $guest.Dvds.Count -eq 1) 'Finish retry checkpoint'
        $script:f.Hold = ''
        Assert-RejectedFixture $start '可启动' 'no start in the middle of Finish'
        $script:f.Vhd.DiskIdentifier = [guid]::NewGuid()
        Assert-RejectedFixture $finish '磁盘身份不符' 'disk swap during Finish retry'
        $script:f.Vhd.DiskIdentifier = [guid]$record.DiskId
        $guest.Dvds[0].Path = 'fixture/unexpected'
        Assert-RejectedFixture $finish '异常光驱' 'foreign DVD during Finish retry'
        $guest.Dvds[0].Path = $paths.Answer
        $script:f.Media[$paths.Tools] = 'f' * 64
        Assert-RejectedFixture $finish 'fixture media mismatch' 'do not mount stale tools on Finish retry'
        $script:f.Media[$paths.Tools] = $record.ToolsHash
    }
    $script:f.Hold = 'Save-Installed'
    Assert-RejectedFixture $finish 'mock persistence failure' 'interrupted after detaching setup media'
    Assert-Fixture ($record.Stage -eq 'Finishing' -and $guest.Dvds.Count -eq 1 -and $guest.Dvds[0].Path -eq $paths.Tools) 'retry after failed Installed save'
    $script:f.Hold = ''
    & $finish
    & $finish
    Assert-Fixture ($record.Stage -eq 'Installed' -and $guest.Dvds.Count -eq 1 -and $guest.Dvds[0].Path -eq $paths.Tools -and
        $guest.Boot.Count -eq 1 -and $guest.Boot[0].Path -eq $paths.Disk -and $guest.SecureBoot -eq 'On') 'repeatable Finish'
    Assert-Fixture ($script:f.GpuAdds -eq 0 -and -not $record.GpuId) 'GPU opt-in only'
}

$guest.State = 'Running'
Assert-RejectedFixture $gpuOn '关机' 'reject live GPU attach'
$guest.State = 'Off'
Assert-RejectedFixture $gpuOn '一块' 'no GPU available'
$script:f.Gpus = @([pscustomobject]@{Model='A';Index=1;Instance='fixture-gpu';Key='e'*64},
    [pscustomobject]@{Model='B';Index=2;Instance='other-gpu';Key='f'*64})
Assert-RejectedFixture $gpuOn '一块' 'no implicit GPU choice'
$script:f.Gpus = @($script:f.Gpus[0])
$script:f.Hold='GpuBuild'
Assert-RejectedFixture $gpuOn 'driver media failure' 'GPU build refused'
Assert-Fixture ($guest.Partitions.Count -eq 0 -and $record.GpuStage -eq 'None') 'no device after media failure'
$script:f.Hold='GpuAdd'
Assert-RejectedFixture $gpuOn 'attach failure' 'GPU attach failure after DVD'
Assert-Fixture ($guest.Dvds.Count -eq 2 -and $record.GpuStage -eq 'Preparing') 'preparing persisted'
Assert-RejectedFixture $start 'GPU' 'no boot on unfinished attachment'
$script:f.Hold=''
& $gpuOff
Assert-Fixture ($guest.Dvds.Count -eq 1 -and $record.GpuStage -eq 'None') 'detachable after attach failure'
$script:f.Hold='Save-GpuId'
Assert-RejectedFixture $gpuOn '身份写入' 'GPU identity write failure'
Assert-Fixture ($guest.Partitions.Count -eq 0 -and $script:f.GpuRemoves -eq 1) 'only returned adapter undone'
$script:f.Hold=''
& $gpuOff
$script:f.GpuAdds=0; $script:f.GpuRemoves=0
& $gpuOn
& $gpuOn
Assert-Fixture ($guest.Partitions.Count -eq 1 -and $script:f.GpuAdds -eq 1 -and $record.GpuId -eq [string]$guest.Partitions[0].Id) 'GPU attached once'
Assert-RejectedFixture $remove 'GpuOff' 'detach before removal'
Assert-Fixture ($guest.Dvds.Count -eq 2 -and $record.GpuStage -eq 'Attached') 'GPU pairing disc attached'
$script:f.Gpus[0].Key='d'*64
Assert-RejectedFixture $start '显卡或驱动' 'changed host driver'
$script:f.Gpus[0].Key='e'*64
$guest.Partitions[0].InstancePath='other-gpu'
Assert-RejectedFixture $start '物理设备' 'swapped GPU path'
$guest.Partitions[0].InstancePath='fixture-gpu'
$savedGpu = $record.GpuId
$record.GpuId = ''
Assert-RejectedFixture $gpuOff '非本工具' 'unrecognized GPU ID'
Assert-RejectedFixture $remove 'GpuOff' 'unknown GPU prevents VM removal'
$record.GpuId = $savedGpu
$guest.Partitions += [pscustomobject]@{Id=[guid]::NewGuid()}
Assert-RejectedFixture $gpuOff '非本工具' 'multiple attached adapters'
$guest.Partitions = @($guest.Partitions[0])
$script:f.Hold=Get-IsolationGpuDisc $record $paths
Assert-RejectedFixture $gpuOff 'DVD busy' 'interrupted GPU removal'
Assert-Fixture ($record.GpuStage -eq 'Detaching' -and $guest.Partitions.Count -eq 0) 'GPU removal can resume'
$script:f.Hold=''
& $gpuOff
& $gpuOff
Assert-Fixture ($guest.Partitions.Count -eq 0 -and $script:f.GpuRemoves -eq 1 -and -not $record.GpuId -and $guest.Dvds.Count -eq 1 -and $record.GpuStage -eq 'None') 'GPU detached once'

$gw.Snapshots = @('checkpoint')
Assert-RejectedFixture $remove '检查点' 'reject removal with checkpoints'
$gw.Snapshots = @()
$guest.Disks += [pscustomobject]@{Path='fixture/unexpected'}
Assert-RejectedFixture $remove '额外磁盘' 'reject removal with foreign disk'
$guest.Disks = @()
Assert-RejectedFixture $remove '没有挂接' 'reject missing disk on complete deployment'
$guest.Disks = @($script:f.Vhd)
$script:f.Vhd.DiskIdentifier = [guid]::NewGuid()
Assert-RejectedFixture $remove '磁盘身份不符' 'do not unregister after same-path disk swap'
$script:f.Vhd.DiskIdentifier = [guid]$record.DiskId
$clean = $script:f.Adapters
$script:f.Adapters += [pscustomobject]@{SwitchId=$record.SwitchId; VMId=[guid]::NewGuid(); IsManagementOs=$false}
Assert-RejectedFixture $remove '外部成员' 'reject removal with foreign member'
$script:f.Adapters = $clean
Assert-Fixture ($script:f.Removed.Count -eq 0 -and $record.Stage -eq 'Installed') 'no partial removal after guard failures'

# Inject failures between unregister operations. No real VMs or switches exist.
$script:f.Hold = 'Save-Removing'
Assert-RejectedFixture $remove 'mock persistence failure' 'failed to checkpoint removal'
Assert-Fixture ($script:f.Removed.Count -eq 0 -and $record.Stage -eq 'Installed') 'no unregister before durability'
$script:f.Hold = 'HVI-Guest'
Assert-RejectedFixture $remove 'mock VM busy' 'interrupted before guest removal'
$guest.Disks = @()
Assert-RejectedFixture $remove '没有挂接' 'missing disk while retrying removal of an installed guest'
$guest.Disks = @([pscustomobject]@{Path=$paths.Disk})
$script:f.Hold = 'HVI-Gateway'
Assert-RejectedFixture $remove 'mock VM busy' 'interrupted unregister'
Assert-Fixture ($record.Stage -eq 'Removing' -and $script:f.Machines.Count -eq 1 -and
    (Get-IsolationStatus $record $paths).Guest -eq 'Absent') 'resume after partial unregister'
$script:f.Vhd.DiskIdentifier = [guid]::NewGuid()
Assert-RejectedFixture $remove '磁盘身份不符' 'recheck retained VHD during unregister retry'
$script:f.Vhd.DiskIdentifier = [guid]$record.DiskId
$script:f.Machines += [pscustomobject]@{Name='HVI-Guest'; Id=[guid]::NewGuid(); Notes='other'}
Assert-RejectedFixture $remove '身份' 'do not remove a replacement on retry'
$script:f.Machines = @($gw)
$script:f.Hold = 'HVI-Private'
Assert-RejectedFixture $remove 'mock switch busy' 'interrupted switch removal'
Assert-Fixture ($script:f.Machines.Count -eq 0 -and $script:f.Lans.Count -eq 1) 'keep switch for retry'
$script:f.Hold = ''

# The only optional file operation moves our own newly created synthetic marker.
if ($Work) {
    if ($Work -match '^(\\\\|//)' -or $Work.Contains(':') -and $Work -notmatch '^[A-Za-z]:[\\/]') { throw 'Local work directory required' }
    $base = [IO.Path]::GetFullPath([IO.Path]::Combine($PWD.ProviderPath,$Work))
    if (-not [IO.Directory]::Exists($base)) { throw 'Work directory must already exist' }
    $script:retireHome = [IO.Path]::Combine($base, 'machines-' + [guid]::NewGuid().ToString('N'))
    if ([IO.Directory]::Exists($script:retireHome)) { throw 'Fixture directory collision' }
    $script:retireTarget = [IO.Path]::Combine($script:retireHome,'run')
    [void][IO.Directory]::CreateDirectory($script:retireTarget)
    $paths.Dir = $script:retireTarget
    $active = Join-Path $script:retireHome 'active.json'
    $retired = Join-Path $script:retireTarget 'retired.json'
    $stream = [IO.File]::Open($active,'CreateNew','Write','None')
    try {
        $bytes = [Text.Encoding]::ASCII.GetBytes('{"stage":"Removing"}')
        $stream.Write($bytes,0,$bytes.Length)
    } finally { $stream.Dispose() }
    Remove-IsolationRun $record $paths $script:retireHome
    Assert-Fixture ((-not [IO.File]::Exists($active)) -and [IO.File]::ReadAllText($retired) -eq '{"stage":"Removing"}') 'retire only synthetic marker'
    Assert-Fixture (($script:f.Removed -join ',') -eq 'HVI-Guest,HVI-Gateway,HVI-Private' -and
        $script:f.Lans.Count -eq 0 -and $script:f.Vhd.Path -eq $paths.Disk -and @(Get-VMSwitch).Count -eq 1) 'retire once, retain VHD and outside switch'
} else {
    Write-Output 'SKIP retirement marker move (supply -Work to include)'
}
Assert-Fixture ((Get-IsolationStatus $null $null).Stage -eq 'None') 'no active deployment'
Write-Output "PASS machines offline ($script:passed assertions, in-memory virtualization only)"
