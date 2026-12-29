#requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateSet('Plan','Check','Enable','Install','Start','Status','Stop','Finish','GpuOn','GpuOff','Remove')]
    [string]$Action='Plan',
    [switch]$Apply, [switch]$EnableHyperV, [switch]$Download, [switch]$Console, [switch]$Automatic,
    [switch]$ConfirmInstalled, [switch]$ConfirmRemoval, [switch]$ExperimentalGpu,
    [string]$WindowsIso, [string]$UplinkName, [ValidatePattern('^[0-9a-fA-F]{64}$')][string]$IsoSha256,
    [switch]$InteractiveGpu, [switch]$BundleLocalDriver, [ValidateRange(1,999)][int]$GpuIndex,
    [ValidateRange(2,64)][int]$Cpu,
    [ValidateRange(4,512)][int]$MemoryGB,
    [ValidateRange(64,2048)][int]$DiskGB=120,
    [ValidateRange(0,999)][int]$ImageIndex=0
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\lib\State.ps1"
if ($Action -eq 'Plan') { Get-IsolationPlan; return }
if ($Action -notin 'Check','Status' -and -not $Apply) { throw '需要明确指定 -Apply。尚未检查或修改宿主机。' }
if ($Action -eq 'Remove' -and -not $ConfirmRemoval) { throw '请备份虚拟机、恢复密钥和数据后再指定 -ConfirmRemoval。' }
if ($Action -eq 'Finish' -and -not $ConfirmInstalled) { throw '请确认 Windows 安装完成并正常关机后再指定 -ConfirmInstalled。' }
if ($Action -eq 'GpuOn' -and -not $ExperimentalGpu) { throw 'GPU-P 属于实验选项，需要 -ExperimentalGpu。' }
if (($InteractiveGpu -or $BundleLocalDriver -or $GpuIndex) -and $Action -ne 'GpuOn') { throw '显卡参数只用于 GpuOn。' }
if ($InteractiveGpu -and ($BundleLocalDriver -or $GpuIndex)) { throw '交互模式中请现场选卡并确认是否需要驱动。' }
if ($Automatic -and ($Action -ne 'Install' -or $PSBoundParameters.ContainsKey('Cpu') -or
    $PSBoundParameters.ContainsKey('MemoryGB') -or $PSBoundParameters.ContainsKey('DiskGB'))) {
    throw '自动资源分配仅用于 Install，不能同时指定手动 CPU、内存或磁盘参数。'
}
. "$PSScriptRoot\lib\Readiness.ps1"
. "$PSScriptRoot\lib\WindowsMedia.ps1"
. "$PSScriptRoot\lib\Diagnostics.ps1"
. "$PSScriptRoot\lib\Media.ps1"
. "$PSScriptRoot\lib\Host.ps1"
. "$PSScriptRoot\lib\Gpu.ps1"
. "$PSScriptRoot\lib\Machines.ps1"
. "$PSScriptRoot\lib\Lifecycle.ps1"

$storeLock = $null
$record = $null
$failure = $null
$script:HviPhase='Store'
$finished=$false
try {
    $info = Get-IsolationHost
    if ($Action -eq 'Check') {
        $info
        Show-IsolationGpuInventory @(Get-IsolationGpuInventory $info.Ready)
        return
    }
    if ($Action -eq 'Enable' -or ($Action -eq 'Install' -and $EnableHyperV -and -not $info.Ready)) {
        Enable-IsolationFeature $info
        if (-not $info.Ready) { exit 10 }
        return
    }
    if (-not $info.Ready) { throw 'Hyper-V 尚未就绪。先运行 Check，并按需启用或完成重启。' }
    $homeDir = Get-IsolationHome
    if ($Action -ne 'Install' -and -not [IO.Directory]::Exists($homeDir)) {
        if ($Action -eq 'Status') { Get-IsolationStatus $null $null; return }
        throw '没有本工具的部署记录。'
    }
    $storeLock = Open-IsolationStore $homeDir
    $record = Read-IsolationState $homeDir
    if ($Action -eq 'Install') {
        if (-not $record) {
            $record = New-IsolationRun -Info $info -SourceRoot $PSScriptRoot -HomeDir $homeDir -WindowsIso $WindowsIso -UplinkName $UplinkName -Cpu $Cpu -MemoryGB $MemoryGB -DiskGB $DiskGB -ImageIndex $ImageIndex -Download:$Download -Automatic:$Automatic -IsoSha256 $IsoSha256
        } else {
            if ($IsoSha256 -and $record.WindowsHash -ine $IsoSha256) { throw '指定摘要与已有部署不符。不会切换现有安装盘。' }
            Write-Host '继续已有部署。使用已记录的介质、上联和算力参数。'
        }
    }
    if (-not $record) {
        if ($Action -eq 'Status') { Get-IsolationStatus $null $null; return }
        throw '没有本工具的活动部署。'
    }
    if ($record.Version -eq 2) { Write-Host '检测到 0.2 记录。本次保留原有固定内存和磁盘配置，不做迁移。' }
    $paths = Get-IsolationPaths $homeDir $record
    $script:HviPhase='Operation'
    switch ($Action) {
        'Status' { Get-IsolationStatus $record $paths }
        'Stop'   { Stop-IsolationPair $record }
        'Finish' { Complete-IsolationSetup $record $paths $homeDir }
        'Remove' { Remove-IsolationRun $record $paths $homeDir }
        'GpuOn'  {
            $script:HviPhase='GPU'
            if ($InteractiveGpu) { Request-IsolationGpu $record $paths $homeDir $PSScriptRoot }
            else { Set-IsolationGpu $record $paths $homeDir $true -SourceRoot $PSScriptRoot -GpuIndex $GpuIndex -BundleLocalDriver:$BundleLocalDriver }
        }
        'GpuOff' { Set-IsolationGpu $record $paths $homeDir $false }
        { $_ -in 'Install','Start' } {
            if ($Action -eq 'Install' -and $record.Stage -eq 'Prepared') {
                $script:HviPhase='Machines'
                Initialize-IsolationMachines $record $paths $homeDir
            }
            do {
                $again=$false
                $script:HviPhase='Boot'
                if ($record.Stage -in 'Wired','Ready') {
                    Write-Host '留意来宾窗口。如显示 Press any key，请及时按键从安装盘引导。Windows 已装好时不要再按。' -ForegroundColor Cyan
                }
                Start-IsolationPair $record $paths $homeDir
                if ($Console) {
                    $script:HviPhase='Console'
                    # Open the interactive VM console requested by the operator.
                    Start-Process -FilePath "$env:SystemRoot\System32\vmconnect.exe" -ArgumentList @('localhost','HVI-Guest')
                    if ($Automatic -and $record.Stage -eq 'Ready') {
                        Write-Host '等待期间请在虚拟机内完成安装、首次登录，再让来宾正常关机。也可直接回车退出，稍后用 Start.cmd 菜单 6 再选 4。'
                        if ((Read-Host '已完成首次登录并且来宾已关机，输入 DONE 卸下安装盘并重新启动来宾') -ceq 'DONE') {
                            $script:HviPhase='Finish'
                            Complete-IsolationSetup $record $paths $homeDir
                            $script:HviPhase='GPU'
                            Request-IsolationGpu $record $paths $homeDir $PSScriptRoot
                            $again=$true
                        }
                    }
                }
            } while ($again)
        }
    }
    $finished=$true
} catch {
    $failure=$_
    Write-Host ("操作停止。阶段 "+$script:HviPhase) -ForegroundColor Yellow
    if ($_.Exception -is [System.Management.Automation.RuntimeException] -and $_.FullyQualifiedErrorId -eq $_.Exception.Message) {
        Write-Host $_.Exception.Message -ForegroundColor Yellow
    } else {
        Write-Host ('操作中止。请核对系统版本、权限、可用空间及资源状态。位置 {0} 第 {1} 行，类型 {2}。' -f
            ([IO.Path]::GetFileName($_.InvocationInfo.ScriptName)),$_.InvocationInfo.ScriptLineNumber,$_.Exception.GetType().Name) -ForegroundColor Yellow
    }
    exit 1
} finally {
    if ($storeLock) {
        try {
            if ($Apply -and $Action -notin 'Check','Status' -and ($finished -or $failure)) {
                $report=New-IsolationResult $Action $script:HviPhase $record $failure
                Save-IsolationResult $homeDir $report
                Write-Host '本次摘要保存在 %ProgramData%\HyperV-Isolation\last-result.json。'
            }
        } catch { Write-Warning '摘要写入失败，请核对本次控制台结果。' }
        finally { $storeLock.Dispose() }
    }
}
