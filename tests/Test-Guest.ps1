#requires -Version 5.1
# Offline only. All device, DNS and HTTPS operations are replaced by local fixtures.
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Assert-GuestTest([bool]$Condition, [string]$Reason) {
    if (-not $Condition) { throw "Guest test failed ($Reason)" }
    $script:passed++
}
$script:passed = 0
$script:fixture = ''
$script:phase = ''
$script:probes = 0
$script:seen = @()
$script:guest = Join-Path (Split-Path -Parent $PSScriptRoot) 'guest\Verify-Network.ps1'
$script:expected = '192.0.2.' + '25'
function Get-CimInstance($ClassName, $Filter) {
    switch ($ClassName) {
        'Win32_ComputerSystem' {
            $kind = if ($script:fixture -eq 'physical') { 'Laptop' } else { 'Virtual Machine' }
            [pscustomobject]@{Manufacturer='Microsoft Corporation'; Model=$kind}
        }
        'Win32_OperatingSystem' { [pscustomobject]@{BuildNumber=22621; ProductType=1} }
        'Win32_NetworkAdapter' { [pscustomobject]@{ServiceName='netvsc'} }
        default { throw 'unexpected CIM call' }
    }
}
function Get-NetAdapter {
    [pscustomobject]@{ifIndex=4; Status='Up'; InterfaceGuid='synthetic'}
    if ($script:fixture -eq 'extra') { [pscustomobject]@{ifIndex=5; Status='Down'; InterfaceGuid='other'} }
}
function Get-NetIPAddress($InterfaceIndex,$AddressFamily) {
    $origin = if ($script:fixture -eq 'static') { 'Manual' } else { 'Dhcp' }
    [pscustomobject]@{IPAddress='10.200.40.10'; AddressState='Preferred'; PrefixLength=24; PrefixOrigin=$origin}
}
function Get-NetRoute($PolicyStore) {
    [pscustomobject]@{DestinationPrefix='0.0.0.0/0'; InterfaceIndex=4; NextHop='10.200.40.1'}
    if ($script:fixture -eq 'ipv6') {
        [pscustomobject]@{DestinationPrefix='::/0'; InterfaceIndex=4; NextHop='::1'}
    }
}
function Start-Sleep($Seconds) {}
function Read-Host($Prompt, [switch]$AsSecureString) {
    if ($AsSecureString) {
        $ss = [Security.SecureString]::new()
        foreach ($c in $script:expected.ToCharArray()) { $ss.AppendChar($c) }
        return $ss
    }
    $script:phase = switch -Regex ($Prompt) {
        'START' { 'normal' }
        'DOWN' { 'blocked' }
        'UP' { 'recovered' }
        default { throw 'unexpected prompt' }
    }
    if ($script:fixture -eq 'cancel') { return '' }
    if ($script:phase -eq 'recovered' -and $script:fixture -in 'leak-cancel','cancel-up') { return '' }
    if ($script:phase -eq 'blocked' -and $script:fixture -eq 'cancel-down') { return '' }
    switch ($script:phase) {
        'normal' { 'START' }
        'blocked' { 'DOWN' }
        'recovered' { 'UP' }
    }
}
function Write-Host([string]$Message) { $script:seen += $Message }

. $script:guest
function Invoke-GuestDns {
    $script:probes++
    if ($script:phase -eq 'blocked' -and $script:probes -eq 7 -and $script:fixture -eq 'leak-exception') { throw 'probe' }
    if ($script:phase -ne 'blocked' -or $script:fixture -in 'dns-leak','leak-cancel','leak-exception') { return 'answer' }
    return 'silent'
}
function Invoke-GuestHttps([bool]$Pinned,[string[]]$Expected) {
    $script:probes++
    if ($Expected.Count -ne 1 -or $Expected[0] -ne $script:expected) { throw 'expected addresses' }
    if ($script:phase -eq 'blocked') {
        if ($script:fixture -eq 'ip-leak' -and $Pinned) { return 'mismatch' }
        if ($script:fixture -eq 'ambiguous' -and -not $Pinned) { return 'unknown' }
        return 'silent'
    }
    if ($script:fixture -eq 'bad-baseline') { return 'mismatch' }
    if ($script:fixture -eq 'bad-recovery' -and $script:phase -eq 'recovered') { return 'silent' }
    return 'match'
}

Assert-GuestTest (Test-GuestIPv4 $script:expected) 'IPv4 accepted'
Assert-GuestTest (-not (Test-GuestIPv4 '1.2.3.4.5')) 'malformed IPv4'
Assert-GuestTest (-not (Test-GuestIPv4 '192.0.2.999')) 'octet range'
Assert-GuestTest (-not (Test-GuestIPv4 '192.0.2.01')) 'ambiguous IPv4'
$success = '__probe__200/0.125000'
$failed = '__probe__000/0.000000'
$allow = @($script:expected, '192.0.2.26')
Assert-GuestTest ((Get-GuestHttpsResult $true $allow 0 @("ip=$script:expected",'',$success)) -eq 'match') 'fixed-IP HTTPS'
Assert-GuestTest ((Get-GuestHttpsResult $false $allow 0 @('192.0.2.26',$success)) -eq 'match') 'second approved exit'
Assert-GuestTest ((Get-GuestHttpsResult $false $allow 0 @('192.0.2.27',$success)) -eq 'mismatch') 'wrong exit'
Assert-GuestTest ((Get-GuestHttpsResult $true $allow 6 @($failed)) -eq 'unknown') 'pinned DNS failure'
Assert-GuestTest ((Get-GuestHttpsResult $false $allow 6 @($failed)) -eq 'silent') 'hostname resolution failed'
Assert-GuestTest ((Get-GuestHttpsResult $true $allow 28 @($failed)) -eq 'silent') 'timeout without TLS'
Assert-GuestTest ((Get-GuestHttpsResult $true $allow 28 @('__probe__000/0.123456')) -eq 'reachable') 'timeout after TLS'
Assert-GuestTest ((Get-GuestHttpsResult $true $allow 60 @($failed)) -eq 'unknown') 'certificate error'
Assert-GuestTest ((Get-GuestHttpsResult $false $allow 0 @($script:expected,'__probe__200/0.000000')) -eq 'reachable') 'no TLS evidence'
Assert-GuestTest ((Get-GuestHttpsResult $true $allow 0 @("ip=$script:expected","ip=$script:expected",$success)) -eq 'reachable') 'ambiguous HTTPS body'
Assert-GuestTest ((Get-GuestHttpsResult $true $allow 0 @('__probe__403/0.110001')) -eq 'reachable') 'HTTP error'
Assert-GuestTest ((Get-GuestHttpsResult $false $allow 0 @('unexpected')) -eq 'unknown') 'invalid output'
[byte[]]$request = @(1,2,1,0,0,1,0,0,0,0,0,0,1,97,0,0,1,0,1)
[byte[]]$answer = $request + [byte[]]@(192,12,0,1,0,1,0,0,0,20,0,4,192,0,2,25)
$answer[2] = 129
$answer[7] = 1
Assert-GuestTest ((Get-GuestDnsResult $request $answer) -eq 'answer') 'DNS answer'
[byte[]]$copy = $answer.Clone()
$copy[2] = 131
Assert-GuestTest ((Get-GuestDnsResult $request $copy) -eq 'unknown') 'DNS truncated flag'
$copy[2] = 129
$copy[7] = 2
Assert-GuestTest ((Get-GuestDnsResult $request $copy) -eq 'unknown') 'missing trailing DNS answer'
$copy[7] = 1
$copy[$request.Length+1] = $request.Length
Assert-GuestTest ((Get-GuestDnsResult $request $copy) -eq 'unknown') 'DNS cyclic pointer'
[byte[]]$other = $answer[0..($request.Length-1)] + @(1,98,0) + $answer[($request.Length+2)..($answer.Length-1)]
Assert-GuestTest ((Get-GuestDnsResult $request $other) -eq 'unknown') 'DNS unrelated A record'
[byte[]]$chain = $answer[0..($request.Length-1)] + @(192,12,0,5,0,1,0,0,0,20,0,3,1,98,0) + $other[$request.Length..($other.Length-1)]
$chain[7] = 2
Assert-GuestTest ((Get-GuestDnsResult $request $chain) -eq 'answer') 'DNS CNAME with matching address'
$answer[$request.Length + 3] = 5
Assert-GuestTest ((Get-GuestDnsResult $request $answer) -eq 'unknown') 'DNS alias alone'
$answer[$request.Length + 3] = 1
Assert-GuestTest ((Get-GuestDnsResult $request $answer[0..($answer.Length-2)]) -eq 'unknown') 'truncated DNS'
$answer[3] = 2
Assert-GuestTest ((Get-GuestDnsResult $request $answer) -eq 'unknown') 'DNS server failure'
$answer[3] = 0
$answer[1] = 3
Assert-GuestTest ((Get-GuestDnsResult $request $answer) -eq 'unknown') 'wrong DNS transaction'

foreach ($case in @(
    @('pass',0,12), @('physical',3,0), @('extra',3,0), @('ipv6',3,0), @('cancel',2,0),
    @('static',3,0), @('cancel-down',2,3), @('cancel-up',2,9), @('leak-cancel',4,9), @('leak-exception',4,7),
    @('bad-baseline',4,3), @('dns-leak',4,12), @('ip-leak',4,12), @('ambiguous',4,12), @('bad-recovery',4,12)
)) {
    $script:fixture = $case[0]
    $script:probes = 0
    $script:seen = @()
    $code = Invoke-GuestVerification
    Assert-GuestTest ($code -eq $case[1]) "$($case[0]) result"
    Assert-GuestTest ($script:probes -eq $case[2]) "$($case[0]) count"
    Assert-GuestTest (-not ($script:seen -match [regex]::Escape($script:expected))) 'redaction'
    if ($script:fixture -in 'dns-leak','leak-cancel','leak-exception','ip-leak','ambiguous') {
        $warning = [array]::FindIndex([string[]]$script:seen,[Predicate[string]]{param($line) $line -like '断链验收未通过*'})
        $restore = [array]::FindIndex([string[]]$script:seen,[Predicate[string]]{param($line) $line -like '请现在恢复*'})
        Assert-GuestTest ($warning -ge 0 -and $warning -lt $restore) 'alert before restoration prompt'
    }
}
Write-Output "PASS guest offline ($script:passed assertions, simulated probes only)"
