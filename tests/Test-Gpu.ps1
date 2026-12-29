#requires -Version 5.1
# All GPU/driver/storage calls are simulated. Only compile the probe and exercise its pure methods.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Work)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$root=Split-Path -Parent $PSScriptRoot
. "$root\lib\Gpu.ps1"
$script:count=0
function Assert-GpuTest([bool]$OK,[string]$Label) {
    if (-not $OK) { throw "GPU test failed: $Label" }
    $script:count++
}
function Assert-GpuRejection([scriptblock]$Block,[string]$Label) {
    $caught=$false
    try { $null=& $Block } catch { $caught=$true }
    Assert-GpuTest $caught $Label
}
# Add-Type needs a local compiler scratch path. Never call GpuProbe.Run here.
$dir=[IO.Path]::Combine((Resolve-Path -LiteralPath $Work).Path,'gpu-test-'+[guid]::NewGuid().ToString('N'))
if (($dir+'\').StartsWith(($root+'\'),[StringComparison]::OrdinalIgnoreCase)) { throw 'Choose an external test directory.' }
$null=[IO.Directory]::CreateDirectory($dir)
$previousTemp=$env:TEMP
$previousTmp=$env:TMP
try {
    $env:TEMP=$env:TMP=$dir
    if (-not ('Hvi.GpuProbe' -as [type])) {
        Add-Type -TypeDefinition ([IO.File]::ReadAllText("$root\guest\GpuProbe.cs")) -ErrorAction Stop
    }
} finally { $env:TEMP=$previousTemp; $env:TMP=$previousTmp }
Assert-GpuTest ([Hvi.GpuProbe]::LayoutOK()) 'x64 ABI layouts'
$vector=[int[]]::new(256)
foreach ($i in 0..255) { $vector[$i]=$i*17+123 }
Assert-GpuTest ([Hvi.GpuProbe]::Correct($vector)) 'CPU reference result'
Assert-GpuTest (-not [Hvi.GpuProbe]::Correct([int[]]::new(1))) 'length guard'
foreach ($i in 0,17,129,255) {
    $vector[$i]++
    Assert-GpuTest (-not [Hvi.GpuProbe]::Correct($vector)) 'wrong result must not pass'
    $vector[$i]--
}
foreach ($id in 0x10DE,0x1002,0x8086) {
    Assert-GpuTest ([Hvi.GpuProbe]::Matches($id,777,$id,777,0)) 'known adapter'
    Assert-GpuTest (-not [Hvi.GpuProbe]::Matches($id,777,$id,778,0)) 'different device'
    Assert-GpuTest (-not [Hvi.GpuProbe]::Matches($id,777,0x1414,777,0)) 'software vendor'
    foreach ($flag in 1,2,3) { Assert-GpuTest (-not [Hvi.GpuProbe]::Matches($id,777,$id,777,$flag)) 'remote or software flag' }
}

# Stand-ins remain local to the current test file.
function Write-Host {}
function Get-CimInstance($ClassName,$Filter,$ErrorAction) {
    switch ($ClassName) {
        'Win32_VideoController' { $script:video }
        'Win32_PnPSignedDriver' { $script:driver }
        'Win32_ComputerSystem' { $script:computer }
        'Win32_LogicalDisk' { $script:dvd }
        default { throw 'No device calls' }
    }
}
function Get-VMHostPartitionableGpu($ErrorAction) { $script:parts }
function Get-VMGpuPartitionAdapter { throw 'Mock only' }
function Add-VMGpuPartitionAdapter { throw 'Mock only' }
function Remove-VMGpuPartitionAdapter { throw 'Mock only' }
function Read-Host { $script:queue.Dequeue() }
function Set-IsolationGpu($Record,$Paths,$HomeDir,$Enable,$SourceRoot,$SelectedKey,[switch]$BundleLocalDriver) {
    $script:requests+=@([pscustomobject]@{ Key=$SelectedKey;Bundle=[bool]$BundleLocalDriver })
}
function New-GpuFixture([string]$Ven='10DE',[string]$Slot='A') {
    $pci='PCI\VEN_'+$Ven+'&DEV_1234&SUBSYS_12345678&REV_A1\1&01234567&1&000'+$Slot
    $script:video=[pscustomobject]@{Name='Test display'; PNPDeviceID=$pci; DriverVersion='32.0.1.123'; ConfigManagerErrorCode=0}
    $script:driver=[pscustomobject]@{DeviceID=$pci; DeviceClass='DISPLAY'; DriverVersion='32.0.1.123'; IsSigned=$true; InfName='oem175.inf'; Location='PCI 总线 7、设备 0、功能 1'}
    $script:parts=[pscustomobject]@{Name='\\?\'+$pci.Replace('\','#')+'#{'+[guid]::NewGuid().ToString('D')+'}\GPUPARAV'}
}
foreach ($pair in @(@('10DE','NVIDIA'),@('1002','AMD'),@('8086','Intel'))) {
    New-GpuFixture $pair[0]
    $single=@(Get-IsolationGpuInventory)
    Assert-GpuTest ($single.Count -eq 1 -and $single[0].Vendor -ceq $pair[1] -and $single[0].Index -eq 1) 'vendor and actual capability'
    Assert-GpuTest ($single[0].Position -ceq 'PCI 7/0/1') 'same-model location without exposing PnP IDs'
    $driver.Location='unexpected location'
    Assert-GpuTest (-not (Get-IsolationGpuInventory).Position) 'untrusted location hidden'
    Assert-GpuTest ($single[0].Inf -ceq 'oem175.inf' -and $single[0].Instance -ceq $parts.Name) 'driver and partition identity'
    Assert-GpuTest ($single[0].Key -cmatch '^[0-9a-f]{64}$' -and (Find-IsolationGpu $single[0].Key).Model -ceq 'Test display') 'stable key'
    Assert-GpuTest ((Select-IsolationGpu $single).Index -eq 1) 'select one'
    Assert-GpuTest ((Get-IsolationGpuInventory $false).Index -eq 0) 'Hyper-V unavailable'
    $video.ConfigManagerErrorCode=43
    Assert-GpuTest ((Get-IsolationGpuInventory).Index -eq 0) 'driver reports an error'
    $video.ConfigManagerErrorCode=0
    $driver.IsSigned=$false
    Assert-GpuTest ((Get-IsolationGpuInventory).Index -eq 0) 'unsigned'
    $driver.IsSigned=$true
    $driver.DriverVersion='1.2'
    Assert-GpuTest ((Get-IsolationGpuInventory).Index -eq 0) 'WMI disagreement'
    $video.DriverVersion=$driver.DriverVersion
    Assert-GpuRejection { Find-IsolationGpu $single[0].Key } 'driver update invalidates binding'
    $driver.InfName='..\untrusted.inf'
    Assert-GpuTest (-not (Get-IsolationGpuInventory).Inf) 'non OEM source rejected'
}
New-GpuFixture '1234'
Assert-GpuTest ((Get-IsolationGpuInventory).Index -eq 0) 'other vendor not guessed'
New-GpuFixture
$firstCard=$video; $firstPart=$parts; $firstDriver=$driver
New-GpuFixture '10DE' 'B'
$secondPart=$parts
$parts=$firstPart
Assert-GpuTest ((Get-IsolationGpuInventory).Index -eq 0) 'same model wrong PCI slot'
$video=@($video,$firstCard);$driver=@($driver,$firstDriver);$parts=@($firstPart,$secondPart)
$choices=@(Get-IsolationGpuInventory)
Assert-GpuTest ($choices.Count -eq 2 -and $choices[0].Key -cne $choices[1].Key) 'identical models have unique identities'
Assert-GpuRejection { Select-IsolationGpu $choices } 'ambiguous selection'
Assert-GpuRejection { Select-IsolationGpu $choices 3 } 'invalid number'
Assert-GpuTest ((Select-IsolationGpu $choices 2).Instance -ceq $secondPart.Name) 'choose exact second device'
$requests=@()
$record=[pscustomobject]@{Version=3; GpuStage='None'}
$queue=[Collections.Queue]::new(@('','2','','1','GPU','2','GPU+DRIVER','3'))
Request-IsolationGpu $record $null 'fake' 'fake'
Request-IsolationGpu $record $null 'fake' 'fake'
Assert-GpuTest ($requests.Count -eq 0) 'skip before and after selection'
Request-IsolationGpu $record $null 'fake' 'fake'
Request-IsolationGpu $record $null 'fake' 'fake'
Assert-GpuTest ($requests.Count -eq 2 -and $requests[0].Key -ceq $choices[0].Key -and -not $requests[0].Bundle) 'adapter only'
Assert-GpuTest ($requests[1].Key -ceq $choices[1].Key -and $requests[1].Bundle) 'opt-in driver pairing'
Assert-GpuRejection { Request-IsolationGpu $record $null 'fake' 'fake' } 'invalid interactive number'
$parts=@($firstPart,$firstPart)
Assert-GpuTest (@(Get-IsolationGpuInventory | Where-Object { $_.Index }).Count -eq 0) 'duplicate partition candidates'
foreach ($bad in '','PCI','USB#VEN_10DE','..\fake','display','PCI\VEN_10DE&DEV_1234\1\extra') {
    Assert-GpuTest (-not (ConvertTo-IsolationPci $bad)) 'malformed path'
}

# Extract only the expected functions to be simulated, never the real probe or the driver entry point.
$err=$null
$tree=[Management.Automation.Language.Parser]::ParseFile("$root\guest\Verify-Compute.ps1",[ref]$null,[ref]$err)
if ($err.Count) { throw 'Guest parser error' }
$names='Get-ComputeDriverState','Test-ComputeProfile','Read-ComputePair','Install-ComputePackage','Get-ComputeOutcome','Invoke-ComputeCheck'
foreach ($name in $names) {
    $fn=$tree.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq $name},$true)
    if (-not $fn -or $fn.Extent.Text -match 'pnputil\.exe|\[Hvi\.GpuProbe\]|Add-Type|GetCurrent\(') { throw 'Unexpected native action' }
    . ([scriptblock]::Create($fn.Extent.Text))
}
$mockFile=[IO.Path]::Combine($dir,'test.json')
function Get-Item($LiteralPath) {
    if ($LiteralPath -ne ('G'+':\GPU.json')) { throw 'unexpected path' }
    [IO.FileInfo]::new($mockFile)
}
function Get-ChildItem { [pscustomobject]@{FullName='stub.cat'} }
function Get-AuthenticodeSignature { [pscustomobject]@{Status=$script:signature} }
function Test-Path { $true }
function Test-ComputeAdmin { $script:admin }
function Invoke-ComputeProbe { $script:probe }
function Invoke-ComputeDriverTool($Inf) {
    if ($Inf -ne ('G'+':\DRV\mock.inf')) { throw 'unexpected driver file' }
    $script:installs++
    $script:pnprc
}
function Start-Process {
    $script:elevations++
    [pscustomobject]@{ExitCode=$script:promptCode}
}
function Join-Path($Path,$ChildPath) { [IO.Path]::Combine($Path,$ChildPath) }
$tools='T'+':\'
$computer=[pscustomobject]@{Manufacturer='Microsoft Corporation';Model='Virtual Machine';NumberOfLogicalProcessors=6;TotalPhysicalMemory=8GB}
$dvd=@([pscustomobject]@{DeviceID=('T'+':');VolumeName='HVI_TOOLS'})
$graphics=[pscustomobject]@{DeviceID=('G'+':');VolumeName='HVI_GPU'}
$info=[pscustomobject]@{Schema=1;VendorId='10DE';DeviceId='1234';Model='Sample';Driver='32.2.3.4';Package=$true;Inf='mock.inf'}
New-GpuFixture
Assert-GpuTest ((Get-ComputeDriverState $info @()) -eq 'NotVisible') 'unknown guest adapter'
Assert-GpuTest ((Get-ComputeDriverState $info @($video,$video)) -eq 'Ambiguous') 'two guest devices'
Assert-GpuTest ((Get-ComputeDriverState $info @($video)) -eq 'DifferentVersion') 'guest driver mismatch'
$video.DriverVersion=$info.Driver
Assert-GpuTest ((Get-ComputeDriverState $info @($video)) -eq 'VersionMatched') 'guest driver version matched'
$video.ConfigManagerErrorCode=43
Assert-GpuTest ((Get-ComputeDriverState $info @($video)) -eq 'DeviceError 43') 'guest driver reports error'
$probe=[pscustomobject]@{Adapter='sample';DirectCompute='Passed';Cuda='Passed'}
$admin=$false; $signature='Invalid'; $installs=0; $elevations=0; $pnprc=0; $promptCode=2
Assert-GpuTest ((Invoke-ComputeCheck $tools $false) -eq 3) 'no matching DVD'
$dvd+=@($graphics)
[IO.File]::WriteAllText($mockFile,($info|ConvertTo-Json))
Assert-GpuRejection { Invoke-ComputeCheck ($dir+'\') $true } 'local script blocked'
$computer.Model='Other machine'
Assert-GpuRejection { Invoke-ComputeCheck $tools $true } 'native host blocked'
$computer.Model='Virtual Machine'
$dvd+=@($graphics)
Assert-GpuRejection { Invoke-ComputeCheck $tools $true } 'two discs rejected'
$dvd=@($dvd[0],$graphics)
foreach ($bad in '..\demo.inf','OTHER.sys','x.inf:stream','*','x/y.inf','CON.inf','a..b.inf','SPACE .inf','') {
    $info.Inf=$bad
    Assert-GpuTest (-not (Test-ComputeProfile $info)) 'INF path guard'
}
$info.Inf='mock.inf'
Assert-GpuTest ((Invoke-ComputeCheck $tools $false) -eq 0 -and -not $elevations) 'two verified results'
$probe.Cuda='DriverUnavailable'
$queue=[Collections.Queue]::new(@('','DRIVER','DRIVER'))
Assert-GpuTest ((Invoke-ComputeCheck $tools $false) -eq 6) 'DirectCompute only'
$probe.DirectCompute='NotMatched'
Assert-GpuTest ((Invoke-ComputeCheck $tools $false) -eq 4 -and $elevations -eq 1) 'cancelled install does not convert failure to pass'
$promptCode=5
Assert-GpuTest ((Invoke-ComputeCheck $tools $false) -eq 5 -and $elevations -eq 2) 'reboot required, no success claim'
$probe.DirectCompute='Passed'
foreach ($ven in '1002','8086') { $info.VendorId=$ven; Assert-GpuTest ((Get-ComputeOutcome $info $probe) -eq 0) 'non NVIDIA device' }
Assert-GpuRejection { Invoke-ComputeCheck $tools $true } 'requires guest admin'
$admin=$true
Assert-GpuRejection { Invoke-ComputeCheck $tools $true } 'requires valid catalog'
$signature='Valid'
$queue=[Collections.Queue]::new(@('no','INSTALL','INSTALL','INSTALL'))
Assert-GpuTest ((Invoke-ComputeCheck $tools $true) -eq 2 -and -not $installs) 'guest opt-in'
Assert-GpuTest ((Invoke-ComputeCheck $tools $true) -eq 5 -and $installs -eq 1) 'PnP success requires retest'
$pnprc=3010
Assert-GpuTest ((Invoke-ComputeCheck $tools $true) -eq 5 -and $installs -eq 2) 'PnP reboot does not pass probe'
$pnprc=3
Assert-GpuRejection { Invoke-ComputeCheck $tools $true } 'PnP failure'
Write-Output "PASS GPU inventory, managed probe logic and simulated driver handoff ($script:count assertions; no hardware calls)"
