# Local files only. No call to Get-IsolationHost or Open-IsolationStore.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Work)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$source=Split-Path -Parent $PSScriptRoot
. "$source\lib\State.ps1"
. "$source\lib\Host.ps1"

$script:ok=0
function Assert-StateCase([bool]$Pass,[string]$Case) {
    if (-not $Pass) { throw "FAIL state: $Case" }
    $script:ok++
}
function Test-StateRejection([scriptblock]$Block,[string]$Case) {
    $caught=$false
    try { $null=& $Block } catch { $caught=$true }
    Assert-StateCase $caught $Case
}

# Only run the offline plan and missing-consent gates. First verify their position.
$entry = [IO.File]::ReadAllText("$source\Deploy.ps1")
$boundary = $entry.IndexOf('    $info = Get-IsolationHost')
foreach ($guard in 'Get-IsolationPlan','-not $Apply','-not $ConfirmRemoval','-not $ConfirmInstalled','-not $ExperimentalGpu') {
    $pos=$entry.IndexOf($guard)
    Assert-StateCase ($pos -gt 0 -and $pos -lt $boundary) "guard $guard"
}
$plan=& "$source\Deploy.ps1"
Assert-StateCase ($plan.Mode -eq 'OfflinePlan' -and -not $plan.HostChecked -and -not $plan.EgressVerified -and -not $plan.Changes) 'default plan'
foreach ($action in 'Enable','Install','Start','Stop','Finish','Remove','GpuOn','GpuOff') {
    Test-StateRejection { & "$source\Deploy.ps1" -Action $action } "missing apply: $action"
}
foreach ($action in 'Remove','Finish','GpuOn') {
    Test-StateRejection { & "$source\Deploy.ps1" -Action $action -Apply } "second gate: $action"
}

$net='10.42.19.0/24'
foreach ($prefix in '10.0.0.0/8','10.42.16.0/20','10.42.19.0/24','10.42.19.128/25','10.42.19.10/32') {
    Assert-StateCase (Test-IsolationOverlap $net @($prefix)) "overlap $prefix"
}
Assert-StateCase (-not (Test-IsolationOverlap $net @('0.0.0.0/0','10.42.20.0/24','172.16.0.0/12'))) 'non-conflict'
# A few in-memory stand-ins for pure selection and feature control.
function Get-NetRoute { [pscustomobject]@{DestinationPrefix='10.0.0.0/8'} }
Test-StateRejection { Select-IsolationSubnet } 'exhausted LAN candidates'
function Get-VMSwitch {
    foreach ($type in 'Private','Internal','External') { [pscustomobject]@{Name='test-'+$type;SwitchType=$type} }
    [pscustomobject]@{Name='Default Switch';SwitchType='Internal'}
}
Assert-StateCase (@(Get-IsolationUplinks).Count -eq 2) 'only recognized uplinks'
Test-StateRejection { Select-IsolationUplink 'test-Internal' } 'arbitrary internal uplink rejected'
Test-StateRejection { Select-IsolationUplink '*' } 'wildcard rejected'
$script:enabled=0
function Enable-WindowsOptionalFeature([switch]$Online,$FeatureName,[switch]$All,[switch]$NoRestart,[switch]$LimitAccess) {
    if (-not ($Online -and $All -and $LimitAccess -and $NoRestart -and $FeatureName -eq 'Microsoft-Hyper-V-All')) { throw 'incorrect feature request' }
    $script:enabled++
}
$mock=[pscustomobject]@{Ready=$false;Hardware=$false;Feature='Disabled'}
Test-StateRejection { Enable-IsolationFeature $mock } 'firmware guard'
$mock.Hardware=$true
$mock.Feature='DisabledWithPayloadRemoved'
Test-StateRejection { Enable-IsolationFeature $mock } 'missing component source'
$mock.Feature='Disabled'
$null=Enable-IsolationFeature $mock
$mock.Feature='EnablePending'
$null=Enable-IsolationFeature $mock
$mock.Ready=$true
$null=Enable-IsolationFeature $mock
Assert-StateCase ($script:enabled -eq 1) 'no restart or enable on ready/pending'

$folder=Join-Path (Resolve-Path -LiteralPath $Work).Path ('state-'+[guid]::NewGuid().ToString('N'))
if ($folder.StartsWith(($source+'\'),[StringComparison]::OrdinalIgnoreCase)) {throw 'Use a work directory outside source.'}
$null=New-Item -ItemType Directory -Path $folder
$r=New-IsolationIdentity ([guid]::NewGuid().ToString()) 4 8 96 2 $net
$paths=Get-IsolationPaths $folder $r
$null=New-Item -ItemType Directory -Path $paths.Dir
foreach ($key in 'Gateway','Windows','Tools','Answer') {
    [IO.File]::WriteAllText($paths.$key,('fixture-'+$key))
    $hash=$key+'Hash'
    $r.$hash=(Get-FileHash -LiteralPath $paths.$key).Hash
}
Assert-StateCase ($null -eq (Read-IsolationState $folder)) 'empty local record'
Save-IsolationState $folder $r
$r.SwitchId=[guid]::NewGuid().ToString()
Save-IsolationState $folder $r
$current=Read-IsolationState $folder
Assert-StateCase ($current.SwitchId -eq $r.SwitchId -and $current.Run -eq $r.Run) 'atomic replacement'
Assert-StateCase (($current | ConvertTo-Json) -notmatch '(?i)vless://|\\Users\\|NodeUri|password') 'no secrets or user paths'
$r.Run=[guid]::NewGuid().ToString('N')
Test-StateRejection {Save-IsolationState $folder $r} 'different run cannot overwrite'
$r.Run='..\other'
Test-StateRejection {Assert-IsolationState $r} 'traversal'
$r.Run=$current.Run
$r.Client=$r.Wan
Test-StateRejection {Assert-IsolationState $r} 'duplicate MAC'
$r.Client=$current.Client
$r.Stage='Ready'
Test-StateRejection {Assert-IsolationState $r} 'missing IDs'
Test-IsolationMedia $current $paths
[IO.File]::AppendAllText($paths.Gateway,'changed')
Test-StateRejection {Test-IsolationMedia $current $paths} 'modified media'
Assert-StateCase (@(Get-ChildItem -LiteralPath $folder -File).Count -eq 1) 'atomic state has no backup residue'
foreach ($key in 'Gateway','Windows','Tools','Answer') { [IO.File]::Delete($paths.$key) }
[IO.File]::Delete((Join-Path $folder 'active.json'))
[IO.Directory]::Delete($paths.Dir,$false)
[IO.Directory]::Delete($folder,$false)
Write-Output "PASS state offline ($script:ok assertions)"
