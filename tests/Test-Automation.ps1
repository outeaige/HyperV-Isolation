# No actual cmd launcher, device I/O, COM pipe, network or elevation.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Work,[Parameter(Mandatory)][string]$Cache)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$root=Split-Path -Parent $PSScriptRoot
foreach ($file in 'State','Host','Readiness','WindowsMedia','Diagnostics','Media') { . "$root\lib\$file.ps1" }
$Work=Resolve-IsolationMediaPath $Work
if (($Work+'\').StartsWith(($root+'\'),[StringComparison]::OrdinalIgnoreCase)) { throw 'Use a separate work directory.' }
$base=Join-Path $Work ('wizard 中文 & test-'+[guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($base)
$script:count=0
function Assert-Wizard([bool]$Ok,[string]$Case) {
    if (-not $Ok) { throw "FAIL $Case" }
    $script:count++
}
function Assert-WizardRejected([scriptblock]$Call,[string]$Case) {
    $failed=$false
    try { $null=& $Call } catch { $failed=$true }
    Assert-Wizard $failed $Case
}
function Start-Process($FilePath,$ErrorAction) {
    if ($FilePath -cne 'https://www.microsoft.com/zh-cn/software-download/windows11') { throw 'Unexpected command' }
    $sim.Official++
}
function Show-IsolationIsoPicker { $sim.Pickers++; $sim.File }
function Read-Host { if (-not $sim.Inputs.Count) { throw 'unexpected prompt' }; $sim.Inputs.Dequeue() }
function Write-Host {}
function Save-IsolationDependency { throw 'No HTTP in offline tests.' }
function Get-VMSwitch { foreach ($name in 'Default Switch','external') {
    [pscustomobject]@{Name=$name;SwitchType=if ($name -eq 'external') {'External'} else {'Internal'}}
} }
Assert-Wizard ((Select-IsolationUplink -Automatic).Name -eq 'Default Switch') 'default network'
Assert-Wizard ((Select-IsolationUplink external -Automatic).Name -eq 'external') 'explicit uplink'
$size=Get-IsolationSizing 16 18 200GB 6GB 32
Assert-Wizard ($size.Cpu -eq 12 -and $size.StartupGB -eq 8 -and $size.MemoryGB -eq 24 -and $size.DiskGB -eq 120 -and $size.FullGrowthFits) '32 GiB example'
$size=Get-IsolationSizing 2 8 78GB 6GB 12
Assert-Wizard ($size.Cpu -eq 2 -and $size.StartupGB -eq 4 -and $size.MemoryGB -eq 6 -and $size.DiskGB -eq 120 -and -not $size.FullGrowthFits) 'minimum and thin disk'
$size=Get-IsolationSizing 64 96 190GB 6GB 128
Assert-Wizard ($size.Cpu -eq 32 -and $size.StartupGB -eq 8 -and $size.MemoryGB -eq 64 -and $size.DiskGB -eq 120) 'automatic caps'
$size=Get-IsolationSizing 8 10 150GB 7GB 16 5 9 84
Assert-Wizard ($size.Cpu -eq 5 -and $size.StartupGB -eq 6 -and $size.MemoryGB -eq 9 -and $size.DiskGB -eq 84) 'manual maxima'
foreach ($t in 2,3,4,6,8,12,16,20,24,32,48,64,96,128) {
    foreach ($gig in 8,10,12,16,24,32,48,64,128) {
        $n=Get-IsolationSizing $t $gig 240GB 8GB $gig
        Assert-Wizard ($n.Cpu -ge 2 -and $n.Cpu -le $t -and $n.Cpu -le 32 -and $n.Cpu%2 -eq 0 -and
            $n.StartupGB -ge 4 -and $n.StartupGB -le $n.MemoryGB -and $n.MemoryGB -le 64 -and
            $n.MemoryGB -le [math]::Max(4,($gig-6)) -and $n.DiskGB -eq 120) "sizing $t $gig"
    }
}
Assert-WizardRejected { Get-IsolationSizing 2 8 (78GB-1) 6GB 16 } 'low disk'
Assert-WizardRejected { Get-IsolationSizing 1 20 200GB 7GB 24 } 'low threads'
Assert-WizardRejected { Get-IsolationSizing 4 7 200GB 7GB 8 } 'low RAM'
Assert-WizardRejected { Get-IsolationSizing 8 12 200GB 7GB 16 12 } 'cpu beyond host'
Assert-WizardRejected { Get-IsolationSizing 8 12 200GB 7GB 16 6 14 } 'insufficient RAM margin'
$box=Join-Path $base 'ISO'
[void][IO.Directory]::CreateDirectory($box)
$iso=Join-Path $box 'Win11.iso'
$sim=@{Inputs=[Collections.Queue]::new(@('D','F','Q'));Official=0;Pickers=0;File=$iso}
Assert-Wizard ((Resolve-IsolationWindowsIso $base '' -Automatic) -eq $iso -and $sim.Official -eq 1 -and $sim.Pickers -eq 1) 'fixed official address and picker stub'
[IO.File]::WriteAllText($iso,'fixture only')
Assert-Wizard ((Resolve-IsolationWindowsIso $base '' -Automatic) -eq $iso -and $sim.Pickers -eq 1) 'single local ISO'
[IO.File]::WriteAllText((Join-Path $box 'another.iso'),'fixture only')
Assert-WizardRejected { Resolve-IsolationWindowsIso $base '' -Automatic } 'multiple media no silent selection'
Assert-Wizard ((Resolve-IsolationWindowsIso $base $iso -Automatic) -eq $iso) 'explicit local file'
Assert-WizardRejected { Enable-IsolationFeature ([pscustomobject]@{Ready=$false;Hardware=$true;Feature='Enabled'}) } 'VMMS unavailable'
$editions=@([pscustomobject]@{Name='sample';Version='10';Index=3})
$sim=@{Inputs=[Collections.Queue]::new(@('','3','1','03','9999','-1'))}
Assert-Wizard ((Select-IsolationEdition $editions) -eq 0) 'manual setup'
Assert-Wizard ((Select-IsolationEdition $editions) -eq 3) 'image index'
foreach ($index in 1..4) { Assert-WizardRejected { Select-IsolationEdition $editions } 'bad index' }

$r=New-IsolationIdentity ([guid]::NewGuid().ToString()) 4 8 96 0 '10.22.33.0/24'
Assert-Wizard ((Get-IsolationPipePath $r).Substring(9) -ceq ('HVI-'+$r.Run)) 'local pipe id'
Assert-WizardRejected { Get-IsolationPipePath @{Run='..\other'} } 'pipe injection'
$state=@{Partial='';Since=-1;Stable=$false;Last=''}
$lf=[char]10
Read-IsolationSignal $state "HVI1 WAIT DHCP$lf" 10
Assert-Wizard ($state.Last -ceq 'DHCP' -and -not $state.Stable) 'waiting'
Read-IsolationSignal $state 'HVI1 RE' 100
Read-IsolationSignal $state ("ADY"+[char]13+$lf) 200
Assert-Wizard ($state.Last -ceq 'READY' -and -not $state.Stable) 'partial message'
Read-IsolationSignal $state "HVI1 READY$lf" 220
Assert-Wizard (-not $state.Stable) 'no stale burst'
Read-IsolationSignal $state "HVI1 READY$lf" 4300
Assert-Wizard $state.Stable 'two spaced samples'
Read-IsolationSignal $state "HVI1 DOWN$lf" 4500
Assert-Wizard (-not $state.Stable) 'reset on failure'
Read-IsolationSignal $state "HVI1 READY$lf" 8000
Read-IsolationSignal $state "HVI1 READY$lf" 23000
Assert-Wizard (-not $state.Stable) 'old sample rejected'
Read-IsolationSignal $state ("HVI1 READY"+$lf+"invalid"+$lf) 27000
Assert-Wizard (-not $state.Stable) 'malformed signal'
foreach ($code in 'OFFLINE_DEMO','MODULES','FIREWALL','WAN','LAN','POLICY','CONFIG','DHCP_SERVER','DHCP_CLIENT','SUBNET_CONFLICT','TUNNEL_ROUTE','INTERNAL') {
    Assert-WizardRejected { Read-IsolationSignal $state "HVI1 BLOCKED $code$lf" 30000 } "block $code"
    Assert-Wizard ($state.Last -ceq $code) 'fixed reason'
}
Assert-WizardRejected { Read-IsolationSignal $state ('x'*65) 40000 } 'bounded input'
$err=$null
try { throw 'PRIVATE-SAMPLE' } catch { $err=$_ }
$report=New-IsolationResult 'Install' 'WindowsMedia' $r $err
Assert-Wizard ($report.ExitCode -eq 1 -and $report.Stage -ceq 'Prepared' -and -not $report.EgressVerified) 'honest failure'
Save-IsolationResult $base $report
$report=New-IsolationResult 'Install' 'Boot' $r $null
Save-IsolationResult $base $report
$last=[IO.File]::ReadAllText((Join-Path $base 'last-result.json')) | ConvertFrom-Json
Assert-Wizard ($last.ExitCode -eq 0 -and -not $last.WindowsInstallVerified) 'report replace'
$bad=New-IsolationResult 'PRIVATE-SAMPLE' 'PRIVATE-SAMPLE' @{Stage='PRIVATE-SAMPLE'} $err
Assert-Wizard (($bad | ConvertTo-Json) -notmatch 'PRIVATE-SAMPLE') 'redaction'

[IO.File]::Copy((Join-Path $root 'dependencies.lock.json'),(Join-Path $base 'dependencies.lock.json'))
$entries=@(Read-IsolationLock $base)
$side=Join-Path $base 'offline-cache'
$dest=Join-Path $base 'target'
[void][IO.Directory]::CreateDirectory($side)
$from=Join-Path $side $entries[0].name
[IO.File]::Copy((Join-Path (Resolve-IsolationMediaPath $Cache) $entries[0].name),$from)
Assert-WizardRejected { Get-IsolationDependencies $base $dest } 'incomplete cache'
Assert-IsolationFile (Join-Path $dest $entries[0].name) $entries[0]
[IO.File]::WriteAllText((Join-Path $side $entries[1].name),'corrupt')
Assert-WizardRejected { Get-IsolationDependencies $base $dest } 'corrupt cache'
Assert-Wizard (-not [IO.File]::Exists((Join-Path $dest $entries[1].name))) 'corrupt file never copied'

foreach ($name in 'Start.cmd','一键部署.cmd') {
    $raw=[IO.File]::ReadAllText((Join-Path $root $name))
    Assert-Wizard ($raw -notmatch '[^\x00-\x7F]|(?<!\r)\n' -and $raw.Contains('-Verb RunAs') -and $raw.Contains('-NoProfile')) 'launcher format'
    Assert-Wizard (($raw.Contains(' -Quick')) -eq ($name -ne 'Start.cmd')) 'quick switch'
    $cmdLine=($raw -split '\r\n' | Where-Object { $_.StartsWith('"%HVI_PS%"') })
    $expr=($cmdLine -split '-Command "')[1].TrimEnd('"')
    $errors=$null
    $null=[Management.Automation.Language.Parser]::ParseInput($expr,[ref]$null,[ref]$errors)
    Assert-Wizard ($errors.Count -eq 0) 'launcher PS syntax'
}

# Execute Start.ps1 only with a fake sibling Deploy.ps1 in the fresh test directory.
$wizard=Join-Path $base 'Start.ps1'
[IO.File]::Copy((Join-Path $root 'Start.ps1'),$wizard)
$stub=@(
    'param($Action,[switch]$Apply,[switch]$Download,[switch]$Console,[switch]$EnableHyperV,[switch]$Automatic,[switch]$ConfirmRemoval,[switch]$ExperimentalGpu,[switch]$InteractiveGpu,[switch]$ConfirmInstalled)'
    '$sim.Calls++; $sim.Parameters=$PSBoundParameters'
    'exit $sim.Response'
)
[IO.File]::WriteAllLines((Join-Path $base 'Deploy.ps1'),[string[]]$stub)
$actions='Plan','Install','Check','Status','Start','Stop','Finish','GpuOn','GpuOff','Remove'
$confirm=@{1='YES';6='DONE';9='REMOVE'}
foreach ($i in 0..9) {
    $sim=@{Calls=0;Response=0;Inputs=[Collections.Queue]::new()}
    $sim.Inputs.Enqueue([string]$i)
    if ($confirm.ContainsKey($i)) { $sim.Inputs.Enqueue($confirm[$i]) }
    if ($i) { $sim.Inputs.Enqueue('') }
    & $wizard
    Assert-Wizard ($LASTEXITCODE -eq 0 -and -not $sim.Inputs.Count -and $sim.Calls -eq [int]($i -ne 0)) "menu $i"
    if (-not $i) { continue }
    $p=$sim.Parameters
    Assert-Wizard ($p.Action -eq $actions[$i] -and $p.ContainsKey('Apply') -eq ($i -notin 2,3)) "flags $i"
    if ($i -eq 1) { Assert-Wizard ($p.Download -and $p.Console -and $p.EnableHyperV -and $p.Automatic) 'install arguments' }
    if ($i -eq 6) { Assert-Wizard $p.ConfirmInstalled 'finish guard' }
    if ($i -eq 7) { Assert-Wizard ($p.ExperimentalGpu -and $p.InteractiveGpu) 'GPU guard' }
    if ($i -eq 9) { Assert-Wizard $p.ConfirmRemoval 'remove guard' }
}
foreach ($i in 1,6,9) {
    $sim=@{Calls=0;Inputs=[Collections.Queue]::new(@([string]$i,'NO'))}
    & $wizard
    Assert-Wizard ($LASTEXITCODE -eq 2 -and -not $sim.Calls) "cancel $i"
}
foreach ($code in 0,1,10) {
    $sim=@{Calls=0;Response=$code;Inputs=[Collections.Queue]::new(@('YES',''))}
    & $wizard -Quick
    Assert-Wizard ($LASTEXITCODE -eq $code -and $sim.Parameters.Automatic -and $sim.Parameters.Action -eq 'Install' -and $sim.Calls -eq 1) "quick $code"
}
$sim=@{Calls=0;Inputs=[Collections.Queue]::new(@('no'))}
& $wizard -Quick
Assert-Wizard ($LASTEXITCODE -eq 2 -and -not $sim.Calls) 'quick decline'
Write-Output "PASS wizard, sizing, reports, local cache and serial protocol ($script:count assertions)"
exit 0
