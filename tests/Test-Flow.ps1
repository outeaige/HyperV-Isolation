#requires -Version 5.1
# Invoke the unmodified dispatcher only. No real project library or Hyper-V import.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Work)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$PSModuleAutoLoadingPreference='None'
if ($Work -notmatch '^[A-Za-z]:[\\/]' -or $Work.Substring(2).Contains(':')) { throw 'Absolute local Work directory required' }
$base = [IO.Path]::GetFullPath($Work)
if (-not [IO.Directory]::Exists($base)) { throw 'Work directory must exist' }
$source = [IO.Path]::GetDirectoryName($PSScriptRoot)
if (($base+'\').StartsWith(($source+'\'),[StringComparison]::OrdinalIgnoreCase)) { throw 'Use a directory outside the source tree' }
$fixtureRoot = [IO.Path]::Combine($base,'flow-' + [guid]::NewGuid().ToString('N'))
if ([IO.Directory]::Exists($fixtureRoot)) { throw 'Fixture directory collision' }
[void][IO.Directory]::CreateDirectory("$fixtureRoot\lib")
$dispatch = "$fixtureRoot\Deploy.ps1"
[IO.File]::Copy("$source\Deploy.ps1",$dispatch,$false)
$stubs = @()
foreach ($unit in 'State','Readiness','WindowsMedia','Diagnostics','Media','Host','Gpu','Machines','Lifecycle') {
    $stubs += ('. "$PSScriptRoot\lib\' + $unit + '.ps1"')
    [IO.File]::WriteAllText("$fixtureRoot\lib\$unit.ps1",'# Empty fixture. All operations are intercepted by Test-Flow.ps1.')
}

# Child scripts inherit these local functions. Explicitly refuse new commands before invocation.
function Get-IsolationPlan { $sim.Events += 'Plan' }
function Get-IsolationHost {
    $sim.Events += 'Host'
    [pscustomobject]@{Ready=$sim.Ready}
}
function Enable-IsolationFeature($Info) {
    if ($Info.Ready) { throw 'Unexpected enable on ready fixture' }
    $sim.Events += 'Enable'
}
function Get-IsolationHome { $fixtureRoot }
function Open-IsolationStore($HomeDir) {
    if ($HomeDir -ne $fixtureRoot -or ($sim.Lock -and $sim.Lock.CanRead)) { throw 'Invalid fixture lock request' }
    $sim.Events += 'Open'
    $sim.Lock = [IO.MemoryStream]::new()
    $sim.Lock
}
function Read-IsolationState($HomeDir) {
    if ($HomeDir -ne $fixtureRoot) { throw 'Unexpected fixture state path' }
    $sim.Events += 'Read'
    $sim.Current
}
function New-IsolationRun($Info,$SourceRoot,$HomeDir,$WindowsIso,$UplinkName,$Cpu,$MemoryGB,$DiskGB,$ImageIndex,
                          [switch]$Download,[switch]$Automatic,$IsoSha256) {
    if ($DiskGB -ne 120 -or $Cpu -or $MemoryGB) { throw 'Unexpected automatic sizing defaults' }
    if (-not $Info.Ready -or $SourceRoot -ne $fixtureRoot -or $HomeDir -ne $fixtureRoot -or $sim.Current) {
        throw 'Unexpected run creation'
    }
    $sim.Events += 'New'
    $sim.Created++
    $sim.Auto = [bool]$Automatic
    $sim.Download = [bool]$Download
    $sim.Current = [pscustomobject]@{Stage='Prepared';Version=3;WindowsHash=('a'*64)}
    $sim.Current
}
function Get-IsolationPaths($HomeDir,$Record) {
    if ($HomeDir -ne $fixtureRoot -or -not $Record) { throw 'Unexpected path request' }
    $sim.Events += 'Paths'
    [pscustomobject]@{Dir=$HomeDir}
}
function Initialize-IsolationMachines($Record,$Paths,$HomeDir) {
    if ($Record.Stage -ne 'Prepared' -or $Paths.Dir -ne $fixtureRoot -or $HomeDir -ne $fixtureRoot) { throw 'Unsafe rewire' }
    $sim.Events += 'Wire'
    if ($sim.Fail -eq 'Machines') { throw 'Mock wiring failed' }
    $Record.Stage = 'Wired'
    $sim.Wired++
}
function Start-IsolationPair($Record,$Paths,$HomeDir) {
    $sim.Events += 'Boot'
    if ($Record.Stage -notin 'Wired','Ready','Installed' -or $sim.Fail -eq 'Boot') { throw 'Mock boot failed' }
    if ($Record.Stage -eq 'Wired') { $Record.Stage = 'Ready' }
    $sim.Running = $true
}
function Stop-IsolationPair($Record) {
    $sim.Events += 'Stop'
    $sim.Running = $false
}
function Complete-IsolationSetup($Record,$Paths,$HomeDir) {
    $sim.Events += 'Finish'
    if ($sim.Running -or $Record.Stage -ne 'Ready') { throw 'Mock guest not ready to finish' }
    $Record.Stage = 'Installed'
}
function Get-IsolationStatus($Record,$Paths) { $sim.Events += 'Status' }
function Remove-IsolationRun { throw 'Unexpected removal' }
function Get-IsolationGpuInventory { $sim.Events += 'ReadGpu' }
function Show-IsolationGpuInventory { $sim.Events += 'ShowGpu' }
function Request-IsolationGpu($Record,$Paths,$HomeDir,$SourceRoot) {
    if ($Record.Stage -ne 'Installed' -or $sim.Running) { throw 'GPU wizard before shutdown' }
    $sim.Events += 'OfferGpu'
}
function Set-IsolationGpu { throw 'Unexpected GPU operation' }
function Start-Process($FilePath,$ArgumentList) {
    if ($FilePath -ne "$env:SystemRoot\System32\vmconnect.exe" -or ($ArgumentList -join ',') -ne 'localhost,HVI-Guest' -or
        -not $sim.Running) { throw 'Unexpected console command' }
    $sim.Events += 'Console'
    if ($sim.Fail -eq 'Console') { throw 'Mock console failed' }
}
function Read-Host($Prompt) {
    $sim.Events += 'Answer'
    if ($Prompt -notlike '*DONE*' -or $sim.Events.Count -gt 25) { throw 'Unexpected interactive prompt' }
    if ($sim.Answer -ceq 'DONE' -and $sim.Shutdown) { $sim.Running = $false }
    $sim.Answer
}
function Write-Host($Object,$ForegroundColor) {}
function Write-Warning($Message) { $sim.Events += 'Warning' }
function New-IsolationResult($Action,$Phase,$Record,$Failure) {
    $sim.Events += 'Report'
    [pscustomobject]@{
        Action=$Action
        Phase=$Phase
        Stage=if ($Record) { $Record.Stage } else { 'None' }
        Failed=[bool]$Failure
    }
}
function Save-IsolationResult($HomeDir,$Report) {
    $sim.Events += 'Save'
    if ($HomeDir -ne $fixtureRoot -or -not $sim.Lock.CanRead) { throw 'Report outside lock' }
    if ($sim.ReportError) { throw 'Mock report save failed' }
    $sim.Reports += $Report
}

$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($dispatch,[ref]$null,[ref]$errors)
if ($errors.Count) { throw 'Invalid dispatcher' }
foreach ($node in $ast.FindAll({param($n) $n -is [Management.Automation.Language.CommandAst]},$true)) {
    if ($node.Extent.Text -cin $stubs) { continue }
    $name = $node.GetCommandName()
    if (-not $name -or $node.InvocationOperator -ne 'Unknown') { throw 'Unexpected script dispatch' }
    $mock = Get-Command -Name $name -CommandType Function -ErrorAction SilentlyContinue
    if (-not $mock -or $mock.ScriptBlock.File -ne $PSCommandPath) { throw "Dispatcher command not intercepted: $name" }
}
foreach ($call in $ast.FindAll({param($n) $n -is [Management.Automation.Language.InvokeMemberExpressionAst]},$true)) {
    if (($call.Expression.Extent.Text + '.' + $call.Member.Extent.Text) -notin
        '[IO.Directory].Exists','[IO.Path].GetFileName','$storeLock.Dispose','$PSBoundParameters.ContainsKey','$_.Exception.GetType') {
        throw 'Unexpected dispatcher method call'
    }
}

function New-FlowFixture {
    @{
        Ready=$true; Current=$null; Running=$false; Answer=''; Shutdown=$true; Fail=''; ReportError=$false
        Created=0; Wired=0; Auto=$false; Download=$false; Events=@(); Reports=@(); Lock=$null
    }
}
$script:checks = 0
function Assert-Flow([bool]$Condition,[string]$Label) {
    if (-not $Condition) { throw "Dispatcher test failed ($Label) $($sim.Events -join ',')" }
    $script:checks++
}
function Invoke-Flow([hashtable]$Options,[int]$ExpectedCode,[string]$ExpectedEvents) {
    $sim.Events = @()
    $sim.Lock = $null
    $sim.Reports = @()
    & $dispatch @Options
    $actual = if ($?) { 0 } else { $LASTEXITCODE }
    Assert-Flow ($actual -eq $ExpectedCode) "exit $actual expected $ExpectedCode"
    Assert-Flow (($sim.Events -join ',') -ceq $ExpectedEvents) "expected $ExpectedEvents"
    if ($sim.Lock) { Assert-Flow (-not $sim.Lock.CanRead) 'lock disposed in finally' }
}
function Assert-FlowReport([string]$Action,[string]$Phase,[string]$Stage,[bool]$Failed) {
    Assert-Flow ($sim.Reports.Count -eq 1 -and $sim.Reports[0].Action -eq $Action -and
        $sim.Reports[0].Phase -eq $Phase -and $sim.Reports[0].Stage -eq $Stage -and
        $sim.Reports[0].Failed -eq $Failed) "$Action $Phase $Stage failed=$Failed"
}

$install = @{Action='Install';Apply=$true;EnableHyperV=$true;Automatic=$true;Download=$true;Console=$true}
$sim = New-FlowFixture
$sim.Ready = $false
Invoke-Flow $install 10 'Host,Enable'
Assert-Flow (-not $sim.Lock -and -not $sim.Current -and -not $sim.Reports.Count) 'reboot before store or provisioning'
$sim.Ready = $true
$sim.Answer = 'DONE'
Invoke-Flow $install 0 'Host,Open,Read,New,Paths,Wire,Boot,Console,Answer,Finish,OfferGpu,Boot,Console,Report,Save'
Assert-Flow ($sim.Auto -and $sim.Download -and $sim.Running) 'pass options and restart after DONE'
Assert-FlowReport Install Console Installed $false
Invoke-Flow $install 0 'Host,Open,Read,Paths,Boot,Console,Report,Save'
Assert-Flow ($sim.Created -eq 1 -and $sim.Wired -eq 1) 'no re-create after installation'
Invoke-Flow @{Action='Status'} 0 'Host,Open,Read,Paths,Status'
Assert-Flow (-not $sim.Reports.Count) 'status does not overwrite last report'

# Inject consecutive failures on the same fixture and retry from the recorded stage.
$sim = New-FlowFixture
$sim.Fail = 'Machines'
Invoke-Flow $install 1 'Host,Open,Read,New,Paths,Wire,Report,Save'
Assert-FlowReport Install Machines Prepared $true
$sim.Fail = 'Boot'
Invoke-Flow $install 1 'Host,Open,Read,Paths,Wire,Boot,Report,Save'
Assert-FlowReport Install Boot Wired $true
$sim.Fail = 'Console'
Invoke-Flow $install 1 'Host,Open,Read,Paths,Boot,Console,Report,Save'
Assert-FlowReport Install Console Ready $true
$sim.Fail = ''
foreach ($answer in 'done','') {
    $sim.Answer = $answer
    Invoke-Flow $install 0 'Host,Open,Read,Paths,Boot,Console,Answer,Report,Save'
    Assert-FlowReport Install Console Ready $false
}
$sim.Answer = 'DONE'
$sim.Shutdown = $false
Invoke-Flow $install 1 'Host,Open,Read,Paths,Boot,Console,Answer,Finish,Report,Save'
Assert-FlowReport Install Finish Ready $true
Assert-Flow ($sim.Created -eq 1 -and $sim.Wired -eq 1) 'retry does not duplicate resources'
Invoke-Flow @{Action='Stop';Apply=$true} 0 'Host,Open,Read,Paths,Stop,Report,Save'
Invoke-Flow @{Action='Finish';Apply=$true;ConfirmInstalled=$true} 0 'Host,Open,Read,Paths,Finish,Report,Save'
Assert-FlowReport Finish Operation Installed $false
$sim.ReportError = $true
$sim.Fail = 'Boot'
Invoke-Flow @{Action='Start';Apply=$true} 1 'Host,Open,Read,Paths,Boot,Report,Save,Warning'
$sim.Fail = ''
Invoke-Flow @{Action='Start';Apply=$true} 0 'Host,Open,Read,Paths,Boot,Report,Save,Warning'
Assert-Flow ($sim.Running -and -not $sim.Reports.Count) 'summary write failure never hides boot result'
"PASS dispatcher offline ($script:checks assertions, no real libraries or console)"
