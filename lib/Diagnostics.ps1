# Restrict the report to known labels and numbers. Never serialize the ErrorRecord or the VM record.
function New-IsolationResult([string]$Action,[string]$Phase,$Record,$Failure) {
    $stage = 'Unknown'
    if ($null -eq $Record) { $stage='None' }
    elseif ($Record.Stage -cin 'Prepared','Wired','Ready','Finishing','Installed','Removing') { $stage=$Record.Stage }
    if ($Action -cnotin 'Enable','Install','Start','Stop','Finish','Remove','GpuOn','GpuOff') { $Action='Other' }
    if ($Phase -cnotin 'Store','Preflight','Dependencies','WindowsMedia','ToolsMedia','GatewayMedia','Machines','Boot','Console','Finish','Operation','GPU') { $Phase='Other' }
    $file=''; $line=0; $kind=''; $code=0
    if ($Failure) {
        $code=1
        $kind=$Failure.Exception.GetType().Name
        if ($kind -cnotmatch '\A[A-Za-z0-9]{1,64}\z') { $kind='Exception' }
        if ($Failure.InvocationInfo) {
            $name=[IO.Path]::GetFileName($Failure.InvocationInfo.ScriptName)
            if ($name -cin 'Deploy.ps1','Host.ps1','State.ps1','Machines.ps1','Media.ps1','Lifecycle.ps1','WindowsMedia.ps1','Readiness.ps1','Gpu.ps1') {
                $file=$name; $line=[int]$Failure.InvocationInfo.ScriptLineNumber
            }
        }
    }
    [pscustomobject][ordered]@{
        Version=(Get-IsolationPlan).Version; UTC=[datetime]::UtcNow.ToString('o')
        Action=$Action; Phase=$Phase; ExitCode=$code; Stage=$stage
        Source=$file; Line=$line; ErrorType=$kind
        WindowsInstallVerified=$false; EgressVerified=$false; GpuWorkloadVerified=$false
    }
}

function Save-IsolationResult([string]$HomeDir,$Result) {
    $path=Join-Path $HomeDir 'last-result.json'
    Assert-LocalPath $path
    $tmp=Join-Path $HomeDir ([guid]::NewGuid().ToString('N')+'.tmp')
    try {
        [IO.File]::WriteAllText($tmp,($Result | ConvertTo-Json),[Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($path)) { [IO.File]::Replace($tmp,$path,($tmp+'.bak')); [IO.File]::Delete($tmp+'.bak') }
        else { [IO.File]::Move($tmp,$path) }
    } finally { if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } }
}
